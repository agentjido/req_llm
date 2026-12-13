defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder do
  @moduledoc """
  OpenAI Responses API-specific ResponseBuilder implementation.

  Handles Responses API-specific requirements:
  - Detects tool calls and corrects finish_reason from :stop to :tool_calls
  - Propagates `response_id` to message metadata for stateless multi-turn
  - Preserves tool call IDs for function outputs

  This fixes:
  - Bug #270: streaming responses lost the `response_id` needed for multi-turn
  - Streaming finish_reason parity: API returns "completed" even with tool calls

  Both paths reduce into one internal ReqLLM.Provider.Reduction value and
  project it with `to_response/2`. A streamed value is rendered first: only
  root multi-agent items are kept, reasoning summary parts are separated, the
  finish reason becomes `:tool_calls` for actionable tool calls, and the
  compaction replay is kept on the message. A buffered value comes from the
  Responses body decoder, which renders the output items itself, and projects
  through `ReqLLM.Provider.Defaults.ResponseBuilder` unchanged.
  """

  @behaviour ReqLLM.Provider.ResponseBuilder
  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.OpenAI.MultiAgent
  alias ReqLLM.Providers.OpenAI.ResponsesAPI
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @summary_part_separator "\n\n"

  @impl ReqLLM.Provider.ResponseBuilder
  def build_response(chunks, metadata, opts) do
    rendered_chunks = render_summary_boundaries(MultiAgent.rendered_chunks(chunks))
    normalized_metadata = normalize_metadata(chunks, metadata, opts[:model])

    with {:ok, rendered} <-
           DefaultBuilder.reduce_output(rendered_chunks, normalized_metadata, opts, :stream),
         {:ok, response} <- DefaultBuilder.to_response(rendered, opts) do
      {:ok, preserve_compaction_replay(response, chunks, metadata, rendered.context)}
    end
  end

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts) do
    {chunks, metadata} = ResponsesAPI.buffered_output(body, model, Keyword.fetch!(opts, :request))

    DefaultBuilder.reduce_output(
      chunks,
      metadata,
      [context: Keyword.get(opts, :context, %ReqLLM.Context{messages: []}), model: model],
      :buffered
    )
  end

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{source: :stream} = reduction, opts) do
    chunks = Reduction.chunks(reduction)
    rendered_chunks = render_summary_boundaries(MultiAgent.rendered_chunks(chunks))
    normalized_metadata = normalize_metadata(chunks, reduction.metadata, reduction.model)

    with {:ok, rendered} <-
           maybe_rereduce_stream(reduction, chunks, rendered_chunks, normalized_metadata),
         {:ok, response} <- DefaultBuilder.to_response(rendered, opts) do
      {:ok, preserve_compaction_replay(response, chunks, reduction.metadata, reduction.context)}
    end
  end

  def to_response(%Reduction{} = reduction, opts), do: DefaultBuilder.to_response(reduction, opts)

  defp maybe_rereduce_stream(reduction, chunks, rendered_chunks, normalized_metadata) do
    cond do
      rendered_chunks != chunks ->
        DefaultBuilder.reduce_output(
          rendered_chunks,
          normalized_metadata,
          [context: reduction.context, model: reduction.model],
          :stream
        )

      normalized_metadata != reduction.metadata ->
        {:ok, Reduction.finish(reduction, normalized_metadata)}

      true ->
        {:ok, reduction}
    end
  end

  defp render_summary_boundaries(chunks) do
    {rendered, _last_part} =
      Enum.map_reduce(chunks, nil, fn
        %StreamChunk{type: :thinking, text: text, metadata: %{summary_index: index} = meta} =
            chunk,
        last_part
        when is_integer(index) and is_binary(text) and text != "" ->
          part = {meta[:item_id], meta[:output_index], index}

          rendered =
            if last_part != nil and last_part != part do
              separator =
                ReqLLM.Message.ContentPart.thinking(@summary_part_separator)
                |> StreamChunk.content_part()

              [separator, chunk]
            else
              [chunk]
            end

          {rendered, part}

        chunk, last_part ->
          {[chunk], last_part}
      end)

    List.flatten(rendered)
  end

  defp preserve_compaction_replay(response, chunks, metadata, context) do
    replay =
      metadata[:responses_replay] ||
        Enum.find_value(Enum.reverse(chunks), & &1.metadata[:responses_replay])

    if replay do
      message = %{
        response.message
        | metadata: Map.put(response.message.metadata, :responses_replay, replay)
      }

      ReqLLM.Context.merge_response(context, %{response | message: message})
    else
      response
    end
  end

  defp normalize_metadata(chunks, metadata, model) do
    has_actionable_tool_calls? = Enum.any?(chunks, &actionable_tool_call_chunk?(&1, model))

    if has_actionable_tool_calls? and finish_reason_is_stop?(metadata[:finish_reason]) do
      Map.put(metadata, :finish_reason, :tool_calls)
    else
      metadata
    end
  end

  defp finish_reason_is_stop?(:stop), do: true
  defp finish_reason_is_stop?("stop"), do: true
  defp finish_reason_is_stop?(_), do: false

  defp actionable_tool_call_chunk?(%StreamChunk{type: :tool_call, name: "structured_output"}, %{
         provider: :azure
       }),
       do: false

  defp actionable_tool_call_chunk?(%StreamChunk{type: :tool_call, metadata: meta}, _model) do
    not ToolCall.flagged_builtin?(meta)
  end

  defp actionable_tool_call_chunk?(_, _), do: false
end

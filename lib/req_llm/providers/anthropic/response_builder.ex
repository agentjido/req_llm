defmodule ReqLLM.Providers.Anthropic.ResponseBuilder do
  @moduledoc """
  Anthropic-specific ResponseBuilder implementation.

  Handles Anthropic's specific requirements:
  - Content blocks must be non-empty when tool_calls are present
  - Maps `tool_use` finish reason to `:tool_calls`

  This fixes bug #269 where streaming tool-call-only responses
  produced empty content blocks that Anthropic's API rejected.

  Both paths reduce into one internal `ReqLLM.Provider.Reduction` value and
  project it with `to_response/2`: the streamed path from the stream chunks
  and metadata, the buffered path from the Messages body that
  `ReqLLM.Providers.Anthropic.Response` decodes. The projection takes the
  Anthropic content block snapshot out of the chunks, projects the rest
  through `ReqLLM.Provider.Defaults.ResponseBuilder`, and then applies the
  rule of the value's `source`: a streamed message with tool calls and no
  content gets one empty text part, and a buffered body without message
  content gives no message.
  """

  @behaviour ReqLLM.Provider.ResponseBuilder
  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction

  @impl ReqLLM.Provider.ResponseBuilder
  def build_response(chunks, metadata, opts) do
    build(chunks, metadata, opts, :stream)
  end

  @doc false
  @spec build_buffered_response([ReqLLM.StreamChunk.t()], map(), keyword()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def build_buffered_response(chunks, metadata, opts) do
    build(chunks, metadata, opts, :buffered)
  end

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts) do
    {chunks, metadata} = ReqLLM.Providers.Anthropic.Response.buffered_output(body, model)

    reduce_output(
      chunks,
      metadata,
      [context: Keyword.get(opts, :context, %ReqLLM.Context{messages: []}), model: model],
      :buffered
    )
  end

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{} = reduction, opts) do
    {blocks, rest} = take_content_blocks(Reduction.chunks(reduction))

    with {:ok, projected} <- without_content_blocks(reduction, blocks, rest),
         {:ok, response} <- DefaultBuilder.to_response(projected, opts) do
      {:ok,
       reduction.source
       |> apply_source_rule(response, rest, reduction.context)
       |> keep_content_blocks(blocks, response.message)}
    end
  end

  defp build(chunks, metadata, opts, source) do
    with {:ok, reduction} <- reduce_output(chunks, metadata, opts, source) do
      to_response(reduction, opts)
    end
  end

  defp reduce_output(chunks, metadata, opts, source) do
    DefaultBuilder.reduce_output(Enum.to_list(chunks), metadata, opts, source)
  end

  defp without_content_blocks(reduction, nil, _rest), do: {:ok, reduction}

  defp without_content_blocks(reduction, _blocks, rest) do
    DefaultBuilder.reduce_output(
      rest,
      reduction.metadata,
      [context: reduction.context, model: reduction.model],
      reduction.source
    )
  end

  defp apply_source_rule(:buffered, response, chunks, context),
    do: preserve_empty_message(response, chunks, context)

  defp apply_source_rule(_source, response, _chunks, _context),
    do: ensure_non_empty_content(response)

  # Keep wire order for unedited messages that contain signed or redacted thinking.
  defp take_content_blocks(chunks) do
    {meta, rest} =
      Enum.split_with(chunks, fn
        %ReqLLM.StreamChunk{type: :meta, metadata: %{anthropic_content_blocks: _}} -> true
        _chunk -> false
      end)

    case List.last(meta) do
      %ReqLLM.StreamChunk{metadata: %{anthropic_content_blocks: blocks}} -> {blocks, rest}
      nil -> {nil, rest}
    end
  end

  defp keep_content_blocks(%{message: %ReqLLM.Message{} = message} = response, blocks, original)
       when is_list(blocks) do
    metadata =
      (message.metadata || %{})
      |> Map.put(:anthropic_content_blocks, blocks)
      |> Map.put(
        :anthropic_content_snapshot,
        Map.take(message, [:content, :reasoning_details, :tool_calls])
      )

    kept = %{message | metadata: metadata}
    %{response | message: kept, context: replace_message(response.context, original, kept)}
  end

  defp keep_content_blocks(response, _blocks, _original), do: response

  # `Context.merge_response/3` appended the message to the context before it got the blocks.
  defp replace_message(%ReqLLM.Context{} = context, old, new) do
    messages = ReqLLM.Context.to_list(context)

    case List.last(messages) do
      ^old -> %{context | messages: List.replace_at(messages, -1, new)}
      _other -> context
    end
  end

  defp replace_message(context, _old, _new), do: context

  defp ensure_non_empty_content(%{message: %{tool_calls: tc, content: []}} = response)
       when is_list(tc) and tc != [] do
    content = [ContentPart.text("")]
    put_in(response.message.content, content)
  end

  defp ensure_non_empty_content(response), do: response

  defp preserve_empty_message(response, chunks, context) do
    if Enum.any?(chunks, &message_chunk?/1) do
      response
    else
      %{response | message: nil, context: context}
    end
  end

  defp message_chunk?(%ReqLLM.StreamChunk{type: type})
       when type in [:content, :content_part, :thinking, :tool_call],
       do: true

  defp message_chunk?(_chunk), do: false
end

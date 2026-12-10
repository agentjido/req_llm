defmodule ReqLLM.Providers.AmazonBedrock.Converse.ResponseBuilder do
  @moduledoc false

  # The Bedrock Converse family on the `ReqLLM.Provider.Reduction` contract.
  #
  # A buffered value comes from `Converse.buffered_output/2`: the content
  # parts in body order as text and thinking chunks, the tool calls (already
  # deduplicated, with their ids and encoded arguments) as tool call chunks,
  # the reasoning details as one meta chunk, and a terminal meta chunk with
  # the finish reason. The metadata holds the response id (`"unknown"` when
  # the body has none), the model name, the Converse usage map, and the
  # provider metadata. `to_response/2` rebuilds today's buffered response from
  # those chunks and merges it into the input context with the request tools,
  # then extracts the object for object requests. The options are the
  # `Converse.parse_response/2` options.
  #
  # A streamed value projects through `Provider.Defaults.ResponseBuilder`,
  # which is the builder the streamed Converse path selects today.

  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.AmazonBedrock.Converse
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts) do
    {chunks, metadata} = Converse.buffered_output(body, opts)

    reduction =
      [source: :buffered, model: catalog_model(model), context: input_context(opts)]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    {:ok, %{reduction | finish_reason: %{reduction.finish_reason | raw: metadata.stop_reason}}}
  end

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{source: :buffered} = reduction, opts) do
    response =
      Context.merge_response(
        reduction.context,
        %Response{
          id: reduction.response_id,
          model: reduction.response_model,
          context: %Context{messages: []},
          message: message(reduction),
          finish_reason: reduction.metadata.finish_reason,
          usage: reduction.usage,
          provider_meta: reduction.provider_meta,
          stream?: false
        },
        tools: opts[:tools]
      )

    final_response =
      cond do
        Converse.json_schema_output?(opts) ->
          AdapterHelpers.extract_object_from_text(response, opts)

        opts[:operation] == :object ->
          extract_and_set_object(response, opts)

        true ->
          response
      end

    {:ok, final_response}
  end

  def to_response(%Reduction{} = reduction, opts), do: DefaultBuilder.to_response(reduction, opts)

  defp message(%Reduction{metadata: %{message_role: nil}}), do: nil

  defp message(%Reduction{metadata: %{message_role: role}} = reduction) do
    chunks = Reduction.chunks(reduction)

    message = %Message{
      role: role,
      content: Enum.flat_map(chunks, &content_part/1),
      reasoning_details: Enum.find_value(chunks, &reasoning_details/1)
    }

    case Enum.flat_map(chunks, &tool_call/1) do
      [] -> message
      tool_calls -> %{message | tool_calls: tool_calls}
    end
  end

  defp content_part(%StreamChunk{type: :content, text: text}), do: [ContentPart.text(text)]
  defp content_part(%StreamChunk{type: :thinking, text: text}), do: [ContentPart.thinking(text)]
  defp content_part(_chunk), do: []

  defp tool_call(%StreamChunk{type: :tool_call, name: name, metadata: metadata}),
    do: [ToolCall.new(metadata.id, name, metadata.buffered_arguments)]

  defp tool_call(_chunk), do: []

  defp reasoning_details(%StreamChunk{type: :meta, metadata: %{reasoning_details: details}}),
    do: details

  defp reasoning_details(_chunk), do: nil

  defp extract_and_set_object(response, opts) do
    extracted_object =
      response
      |> Response.tool_calls()
      |> ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  defp input_context(opts), do: opts[:context] || %Context{messages: []}

  defp catalog_model(%LLMDB.Model{} = model), do: model
  defp catalog_model(_model), do: nil
end

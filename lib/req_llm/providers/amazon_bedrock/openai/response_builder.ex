defmodule ReqLLM.Providers.AmazonBedrock.OpenAI.ResponseBuilder do
  @moduledoc false

  # The Bedrock OpenAI-format family (InvokeModel for `openai.*` models and
  # the OpenAI-compatible Chat Completions routes) on the
  # `ReqLLM.Provider.Reduction` contract.
  #
  # A buffered value comes from `AmazonBedrock.OpenAI.buffered_output/2`: the
  # first choice's message content as text chunks, its tool calls (with the
  # ids and argument strings of the decoded message) as tool call chunks, and
  # a terminal meta chunk with the finish reason. The metadata holds the
  # response id (`"unknown"` when the body has none), the model name, the
  # usage map, the provider metadata, the message role, and whether the
  # message carried a `tool_calls` list. `to_response/2` rebuilds the
  # response that `AmazonBedrock.OpenAI.parse_response/2` has always
  # returned: the context holds only the assistant message, and object
  # requests read the `structured_output` tool call. The options are the
  # `parse_response/2` options.
  #
  # The buffered decode differs from the streamed one on purpose, and the
  # difference stays as the `source` clause of `to_response/2`: a buffered
  # value reads every finish reason outside `stop`, `length`, and
  # `tool_calls` (including `content_filter`) as `:stop`, and drops reasoning
  # text. A streamed value projects through
  # `Provider.Defaults.ResponseBuilder`, which is the builder the streamed
  # Bedrock OpenAI-format path selects today.

  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.ObjectExtraction
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.AmazonBedrock.OpenAI
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts) do
    with {:ok, {chunks, metadata}} <- OpenAI.buffered_output(body, opts) do
      reduction =
        [source: :buffered, model: catalog_model(model), context: input_context(opts)]
        |> Reduction.new()
        |> Reduction.reduce(chunks)
        |> Reduction.finish(metadata)

      {:ok,
       %{
         reduction
         | finish_reason: %{reduction.finish_reason | raw: metadata.raw_finish_reason}
       }}
    end
  end

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{source: :buffered} = reduction, opts) do
    message = message(reduction)

    response = %Response{
      id: reduction.response_id,
      model: reduction.response_model,
      context: %Context{messages: [message]},
      message: message,
      stream?: false,
      stream: nil,
      usage: reduction.usage,
      finish_reason: reduction.metadata.finish_reason,
      provider_meta: reduction.provider_meta
    }

    final_response =
      if opts[:operation] == :object do
        ObjectExtraction.put_tool_call_object(response, opts)
      else
        response
      end

    {:ok, final_response}
  end

  def to_response(%Reduction{} = reduction, opts), do: DefaultBuilder.to_response(reduction, opts)

  defp message(%Reduction{metadata: metadata} = reduction) do
    chunks = Reduction.chunks(reduction)

    message = %Message{
      role: metadata.message_role,
      content: Enum.flat_map(chunks, &content_part/1)
    }

    if metadata.tool_calls? do
      %{message | tool_calls: Enum.flat_map(chunks, &tool_call/1)}
    else
      message
    end
  end

  defp content_part(%StreamChunk{type: :content, text: text}),
    do: [%ContentPart{type: :text, text: text}]

  defp content_part(_chunk), do: []

  defp tool_call(%StreamChunk{type: :tool_call, name: name, metadata: metadata}),
    do: [ToolCall.new(metadata.id, name, metadata.buffered_arguments)]

  defp tool_call(_chunk), do: []

  defp input_context(opts), do: opts[:context] || %Context{messages: []}

  defp catalog_model(%LLMDB.Model{} = model), do: model
  defp catalog_model(_model), do: nil
end

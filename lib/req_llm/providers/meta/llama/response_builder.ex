defmodule ReqLLM.Providers.Meta.Llama.ResponseBuilder do
  @moduledoc false

  # The Meta Llama native payload family (Bedrock InvokeModel for `meta.*`
  # models) on the `ReqLLM.Provider.Reduction` contract.
  #
  # A buffered value comes from `Meta.Llama.buffered_output/2`: the
  # `generation` value as one content chunk (kept even when it is empty) and a
  # terminal meta chunk with the finish reason. The metadata holds a
  # generated `llama-` response id, the model name, the usage map, the
  # provider metadata, and the raw `stop_reason`. `to_response/2` rebuilds the
  # response that `Meta.Llama.parse_response/2` has always returned: the
  # context holds only the assistant message. The options are the
  # `parse_response/2` options.
  #
  # The buffered and streamed paths differ, and the difference stays as the
  # `source` clause of `to_response/2`: a buffered value always has one text
  # part, even an empty one, and no reasoning details. A streamed value
  # projects through `Provider.Defaults.ResponseBuilder`, which is the builder
  # the streamed Bedrock Llama path selects today.

  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.Meta.Llama
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts) do
    with {:ok, {chunks, metadata}} <- Llama.buffered_output(body, opts) do
      reduction =
        [source: :buffered, model: catalog_model(model), context: input_context(opts)]
        |> Reduction.new()
        |> Reduction.reduce(chunks)
        |> Reduction.finish(metadata)

      {:ok, %{reduction | finish_reason: %{reduction.finish_reason | raw: metadata.stop_reason}}}
    end
  end

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{source: :buffered} = reduction, _opts) do
    message = %Message{
      role: :assistant,
      content: reduction |> Reduction.chunks() |> Enum.flat_map(&content_part/1)
    }

    {:ok,
     %Response{
       id: reduction.response_id,
       model: reduction.response_model,
       context: %Context{messages: [message]},
       message: message,
       stream?: false,
       stream: nil,
       usage: reduction.usage,
       finish_reason: reduction.metadata.finish_reason,
       provider_meta: reduction.provider_meta
     }}
  end

  def to_response(%Reduction{} = reduction, opts), do: DefaultBuilder.to_response(reduction, opts)

  defp content_part(%StreamChunk{type: :content, text: text}),
    do: [%ContentPart{type: :text, text: text}]

  defp content_part(_chunk), do: []

  defp input_context(opts), do: opts[:context] || %Context{messages: []}

  defp catalog_model(%LLMDB.Model{} = model), do: model
  defp catalog_model(_model), do: nil
end

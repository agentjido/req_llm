defmodule ReqLLM.Providers.Reflection.ResponseBuilder do
  @moduledoc false

  # Both paths reduce into one `ReqLLM.Provider.Reduction` value. A streamed
  # value projects through `Provider.Defaults.ResponseBuilder`; when that
  # response has an object content part, the content is rebuilt from the
  # value's accumulated text and thinking. A buffered value projects through
  # the default builder unchanged, as the buffered Reflection decode does.

  @behaviour ReqLLM.Provider.ResponseBuilder
  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction

  @impl ReqLLM.Provider.ResponseBuilder
  def build_response(chunks, metadata, opts) do
    with {:ok, reduction} <- DefaultBuilder.reduce_output(chunks, metadata, opts, :stream) do
      to_response(reduction, opts)
    end
  end

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts), do: DefaultBuilder.from_buffered(body, model, opts)

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{source: :stream} = reduction, opts) do
    with {:ok, response} <- DefaultBuilder.to_response(reduction, opts) do
      if Enum.any?(response.message.content, &match?(%{type: :object}, &1)) do
        {:ok, text_content_response(response, reduction)}
      else
        {:ok, response}
      end
    end
  end

  def to_response(%Reduction{} = reduction, opts) do
    DefaultBuilder.to_response(reduction, opts)
  end

  defp text_content_response(response, %Reduction{accumulator: acc, context: context}) do
    text = ChunkAccumulator.finalize_text(acc)
    thinking = ChunkAccumulator.finalize_thinking(acc)
    content = [ContentPart.text(text)]

    content =
      if thinking == "", do: content, else: content ++ [ContentPart.thinking(thinking)]

    ReqLLM.Context.merge_response(context, %{
      response
      | message: %{response.message | content: content}
    })
  end
end

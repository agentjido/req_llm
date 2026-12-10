defmodule ReqLLM.Providers.XAI.ResponseBuilder do
  @moduledoc false

  # Both paths reduce into one `ReqLLM.Provider.Reduction` value. A streamed
  # value gets the watermark from the stream headers and projects through
  # `Provider.Defaults.ResponseBuilder`. A buffered value comes from the
  # OpenAI Chat Completions body decoder and projects through the default
  # builder unchanged; `ReqLLM.Providers.XAI` adds the buffered watermark
  # after decoding, as before.

  @behaviour ReqLLM.Provider.ResponseBuilder
  @behaviour ReqLLM.Provider.Reduction

  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.XAI.Watermark

  @impl ReqLLM.Provider.ResponseBuilder
  def build_response(chunks, metadata, opts) do
    with {:ok, reduction} <-
           DefaultBuilder.reduce_output(chunks, put_watermark(metadata), opts, :stream) do
      DefaultBuilder.to_response(reduction, opts)
    end
  end

  @impl ReqLLM.Provider.Reduction
  def from_buffered(body, model, opts), do: DefaultBuilder.from_buffered(body, model, opts)

  @impl ReqLLM.Provider.Reduction
  def to_response(%Reduction{source: :stream, metadata: metadata} = reduction, opts) do
    reduction
    |> Reduction.finish(put_watermark(metadata))
    |> DefaultBuilder.to_response(opts)
  end

  def to_response(%Reduction{} = reduction, opts), do: DefaultBuilder.to_response(reduction, opts)

  defp put_watermark(metadata) do
    provider_meta =
      metadata
      |> Map.get(:provider_meta, %{})
      |> Watermark.put_provider_metadata(Map.get(metadata, :headers, []))

    Map.put(metadata, :provider_meta, provider_meta)
  end
end

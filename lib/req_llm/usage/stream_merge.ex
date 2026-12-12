defmodule ReqLLM.Usage.StreamMerge do
  @moduledoc false

  alias ReqLLM.Usage.Pipeline

  @type pricing_facts :: %{
          required(:model) => LLMDB.Model.t(),
          required(:pricing_context) => term(),
          required(:http_context) => term(),
          required(:canonical_json) => term()
        }

  @doc false
  @spec merge_chunk(map(), ReqLLM.StreamChunk.t(), pricing_facts()) :: map()
  def merge_chunk(metadata, chunk, pricing) do
    case chunk.type do
      :meta ->
        chunk_meta = chunk.metadata || %{}

        usage = Map.get(chunk_meta, :usage)

        merged_metadata =
          Map.merge(
            metadata,
            Map.drop(chunk_meta, [
              :usage,
              "usage",
              :builtin_tool_started,
              "builtin_tool_started"
            ])
          )

        merged_metadata =
          if match?({:ok, _}, pricing_facts_module(pricing.model.provider)) do
            provider_meta =
              merge_provider_metadata(
                provider_metadata(metadata),
                provider_metadata(chunk_meta),
                pricing.model.provider
              )

            merged_metadata
            |> Map.delete("provider_meta")
            |> Map.put(:provider_meta, provider_meta)
          else
            merged_metadata
          end

        if usage do
          normalized_usage = Pipeline.normalize(usage)

          merged_metadata
          |> Map.update(:usage, normalized_usage, &Pipeline.merge(&1, normalized_usage))
          |> price_stream_usage(pricing)
        else
          if returned_pricing_fact?(provider_metadata(chunk_meta), pricing.model.provider) do
            price_stream_usage(merged_metadata, pricing)
          else
            merged_metadata
          end
        end

      _ ->
        metadata
    end
  end

  defp price_stream_usage(%{usage: usage} = metadata, pricing) do
    context =
      Pipeline.pricing_context(
        pricing.model,
        {:stream, Map.get(metadata, :provider_meta)},
        pricing.pricing_context,
        fn -> {pricing.http_context && pricing.http_context.url, pricing.canonical_json} end
      )

    Map.put(metadata, :usage, Pipeline.price(usage, pricing.model, context))
  end

  defp price_stream_usage(metadata, _pricing), do: metadata

  defp provider_metadata(metadata) do
    case ReqLLM.MapAccess.get_raw(metadata, :provider_meta) do
      provider_meta when is_map(provider_meta) -> provider_meta
      _ -> %{}
    end
  end

  defp pricing_fact_keys(provider) do
    case pricing_facts_module(provider) do
      {:ok, provider_module} -> provider_module.resolved_pricing_fact_keys()
      :error -> []
    end
  end

  defp pricing_facts_module(provider),
    do: ReqLLM.Provider.Declarations.first_party(provider, :resolved_pricing_fact_keys, 0)

  defp returned_pricing_fact?(provider_meta, provider) do
    Enum.any?(pricing_fact_keys(provider), fn key ->
      Map.has_key?(provider_meta, key) or Map.has_key?(provider_meta, Atom.to_string(key))
    end)
  end

  defp merge_provider_metadata(existing, incoming, provider) do
    Enum.reduce(pricing_fact_keys(provider), Map.merge(existing, incoming), fn key, merged ->
      string_key = Atom.to_string(key)

      cond do
        Map.has_key?(incoming, key) -> Map.delete(merged, string_key)
        Map.has_key?(incoming, string_key) -> Map.delete(merged, key)
        true -> merged
      end
    end)
  end
end

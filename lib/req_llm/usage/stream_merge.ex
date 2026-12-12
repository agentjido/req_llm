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

        {merged_metadata, returned_fact?} =
          merge_pricing_facts(merged_metadata, metadata, chunk_meta, pricing.model.provider)

        cond do
          usage ->
            normalized_usage = Pipeline.normalize(usage)

            merged_metadata
            |> Map.update(:usage, normalized_usage, &Pipeline.merge(&1, normalized_usage))
            |> price_stream_usage(pricing)

          returned_fact? ->
            price_stream_usage(merged_metadata, pricing)

          true ->
            merged_metadata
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

  defp merge_pricing_facts(merged, previous, chunk_meta, provider) do
    case ReqLLM.Provider.Declarations.first_party(provider, :resolved_pricing_fact_keys, 0) do
      {:ok, module} ->
        keys = module.resolved_pricing_fact_keys()
        incoming = provider_metadata(chunk_meta)
        {meta, returned?} = merge_provider_metadata(provider_metadata(previous), incoming, keys)
        {merged |> Map.delete("provider_meta") |> Map.put(:provider_meta, meta), returned?}

      :error ->
        {merged, false}
    end
  end

  defp merge_provider_metadata(existing, incoming, keys) do
    Enum.reduce(keys, {Map.merge(existing, incoming), false}, fn key, {merged, returned?} ->
      string_key = Atom.to_string(key)

      cond do
        Map.has_key?(incoming, key) -> {Map.delete(merged, string_key), true}
        Map.has_key?(incoming, string_key) -> {Map.delete(merged, key), true}
        true -> {merged, returned?}
      end
    end)
  end
end

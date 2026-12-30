defmodule ReqLLM.StreamServer.Chunks do
  @moduledoc false

  alias ReqLLM.MapAccess
  alias ReqLLM.StreamChunk

  defp price_stream_usage(%{usage: usage} = metadata, state) do
    context =
      case state.model.provider do
        :openai ->
          ReqLLM.PricingContext.from_openai(
            state.http_context && state.http_context.url,
            Map.get(metadata, :provider_meta),
            state.pricing_context
          )

        :anthropic ->
          ReqLLM.PricingContext.from_anthropic(
            state.http_context && state.http_context.url,
            Map.get(metadata, :provider_meta),
            state.pricing_context,
            state.canonical_json
          )

        _ ->
          state.pricing_context
      end

    Map.put(
      metadata,
      :usage,
      ReqLLM.Usage.Cost.apply(usage, state.model, pricing_context: context)
    )
  end

  defp price_stream_usage(metadata, _state), do: metadata

  defp provider_metadata(metadata) do
    case ReqLLM.MapAccess.get_raw(metadata, :provider_meta) do
      provider_meta when is_map(provider_meta) -> provider_meta
      _ -> %{}
    end
  end

  defp pricing_fact_keys(:openai), do: [:service_tier]

  defp pricing_fact_keys(:anthropic), do: [:service_tier, :inference_geo, :speed]

  defp pricing_fact_keys(_provider), do: []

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

  @spec enqueue_chunks([StreamChunk.t()], ReqLLM.StreamServer.t()) :: ReqLLM.StreamServer.t()
  def enqueue_chunks(chunks, state) do
    {new_queue, updated_metadata, new_obj_acc, telemetry, message_acc, builtin_timing} =
      chunks
      |> Enum.reject(&progress_only_chunk?/1)
      |> Enum.reduce(
        {state.queue, state.metadata, state.object_acc, state.telemetry, state.message_acc,
         state.builtin_tool_timing},
        fn chunk, {queue, metadata, obj_acc, telemetry, msg_acc, timing} ->
          public_chunk = public_stream_chunk(chunk)

          new_queue =
            case public_chunk do
              nil -> queue
              chunk -> :queue.in(chunk, queue)
            end

          updated_metadata =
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
                  if state.model.provider in [:openai, :anthropic] do
                    provider_meta =
                      merge_provider_metadata(
                        provider_metadata(metadata),
                        provider_metadata(chunk_meta),
                        state.model.provider
                      )

                    merged_metadata
                    |> Map.delete("provider_meta")
                    |> Map.put(:provider_meta, provider_meta)
                  else
                    merged_metadata
                  end

                if usage do
                  normalized_usage = ReqLLM.Usage.normalize(usage)

                  merged_metadata
                  |> Map.update(:usage, normalized_usage, fn existing ->
                    ReqLLM.Usage.merge(existing, normalized_usage)
                  end)
                  |> price_stream_usage(state)
                else
                  if returned_pricing_fact?(provider_metadata(chunk_meta), state.model.provider) do
                    price_stream_usage(merged_metadata, state)
                  else
                    merged_metadata
                  end
                end

              _ ->
                metadata
            end

          timing = update_builtin_timing(timing, chunk)

          obj_acc =
            if state.object_json_mode? and content_chunk?(public_chunk) do
              [obj_acc, chunk.text]
            else
              obj_acc
            end

          msg_acc =
            case public_chunk do
              nil -> msg_acc
              chunk -> ReqLLM.Provider.ChunkAccumulator.push(msg_acc, chunk)
            end

          telemetry =
            case {telemetry, public_chunk} do
              {nil, _chunk} -> nil
              {context, nil} -> context
              {context, chunk} -> ReqLLM.Telemetry.observe_stream_chunk(context, chunk)
            end

          {new_queue, updated_metadata, obj_acc, telemetry, msg_acc, timing}
        end
      )

    %{
      state
      | queue: new_queue,
        metadata: updated_metadata,
        object_acc: new_obj_acc,
        telemetry: telemetry,
        message_acc: message_acc,
        builtin_tool_timing: builtin_timing
    }
  end

  # A provider's sign of life that carries nothing. The idle and metadata-waiter
  # timers are given every chunk, so it resets them; it goes no further.
  defp progress_only_chunk?(%StreamChunk{type: :meta, metadata: %{progress_only?: true}}),
    do: true

  defp progress_only_chunk?(_chunk), do: false

  defp public_stream_chunk(%StreamChunk{
         type: :meta,
         metadata: %{req_llm_media: %ReqLLM.Response.MediaCapture{}}
       }),
       do: nil

  # The start of a server-side builtin tool call (e.g. a web search) stays
  # visible to stream consumers as `builtin_tool_started: %{id, name, index}`
  # so they can say what the model is doing while the call runs; the
  # timestamp is telemetry-internal and never leaves the server.
  defp public_stream_chunk(%ReqLLM.StreamChunk{type: :meta, metadata: meta} = chunk)
       when is_map(meta) do
    started = MapAccess.get(meta, :builtin_tool_started)
    metadata = Map.drop(meta, [:builtin_tool_started, "builtin_tool_started"])

    metadata =
      if is_map(started) do
        Map.put(metadata, :builtin_tool_started, %{
          id: MapAccess.get(started, :id),
          name: MapAccess.get(started, :name),
          index: MapAccess.get(started, :index)
        })
      else
        metadata
      end

    if map_size(metadata) == 0 do
      nil
    else
      %{chunk | metadata: metadata}
    end
  end

  defp public_stream_chunk(%ReqLLM.StreamChunk{type: :tool_call, metadata: meta} = chunk)
       when is_map(meta) do
    %{chunk | metadata: Map.drop(meta, [:done_at_unix_nano, "done_at_unix_nano"])}
  end

  defp public_stream_chunk(chunk), do: chunk

  defp content_chunk?(%ReqLLM.StreamChunk{type: :content, text: text}) when is_binary(text),
    do: true

  defp content_chunk?(_chunk), do: false

  # Captures `:added → :done` wall-clock timestamps for server-side
  # builtin tool calls (e.g. web_search_call on the Responses API).
  # Paired chunks carry the same call id: the `:meta` chunk with
  # `builtin_tool_started.id` records the start, the `:tool_call` chunk
  # with `builtin? == true` records the end.
  defp update_builtin_timing(timing, %ReqLLM.StreamChunk{type: :meta, metadata: meta})
       when is_map(meta) do
    case MapAccess.get(meta, :builtin_tool_started) do
      started when is_map(started) ->
        id = MapAccess.get(started, :id)
        t = MapAccess.get(started, :started_at_unix_nano)

        if not is_nil(id) and is_integer(t) do
          Map.update(timing, id, %{start_unix_nano: t}, &Map.put(&1, :start_unix_nano, t))
        else
          timing
        end

      _ ->
        timing
    end
  end

  defp update_builtin_timing(timing, %ReqLLM.StreamChunk{type: :tool_call, metadata: meta})
       when is_map(meta) do
    id = MapAccess.get(meta, :id)
    t = MapAccess.get(meta, :done_at_unix_nano)

    if MapAccess.get(meta, :builtin?) == true and not is_nil(id) and is_integer(t) do
      Map.update(timing, id, %{end_unix_nano: t}, &Map.put(&1, :end_unix_nano, t))
    else
      timing
    end
  end

  defp update_builtin_timing(timing, _chunk), do: timing

  @spec semantic_progress_chunk?(term()) :: boolean()
  def semantic_progress_chunk?(%StreamChunk{type: type})
      when type in [:content, :content_part, :thinking, :tool_call],
      do: true

  def semantic_progress_chunk?(%StreamChunk{type: :meta, metadata: metadata})
      when is_map(metadata) do
    map_size(metadata) > 0 and
      Map.get(metadata, :keepalive?) != true and Map.get(metadata, "keepalive?") != true
  end

  def semantic_progress_chunk?(_chunk), do: false
end

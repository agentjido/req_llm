defmodule ReqLLM.Providers.Google.StreamDecoder do
  @moduledoc false

  import ReqLLM.Providers.Google.ModelSupport, only: [gemini_3_or_later?: 1]

  import ReqLLM.Providers.Google.ResponseDecoder,
    only: [
      extract_grounding_metadata: 1,
      first_candidate_parts: 1,
      signed_text_part?: 1,
      text_thought_signature_metadata: 1
    ]

  import ReqLLM.Providers.Google.Usage, only: [convert_google_usage_for_streaming: 1]

  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.ToolHistory

  # Preserve the provider's original finishReason (and finishMessage, when
  # present) alongside the normalized value. Normalization collapses every
  # unrecognized reason (MALFORMED_FUNCTION_CALL, UNEXPECTED_TOOL_CALL,
  # OTHER, ...) into "error", which makes provider failures undiagnosable
  # downstream.
  defp put_raw_finish_meta(meta, finish_reason, data) do
    finish_message =
      case data do
        %{"candidates" => [%{"finishMessage" => message} | _]} when is_binary(message) -> message
        _ -> nil
      end

    meta
    |> Map.put(:finish_reason_raw, finish_reason)
    |> then(fn m ->
      if finish_message, do: Map.put(m, :finish_message, finish_message), else: m
    end)
  end

  def parse_stream_protocol(chunk, {:json_array, %{buffer: _buffer} = state}) do
    parse_json_array_protocol(chunk, state)
  end

  def parse_stream_protocol(chunk, {:json_array, buffer}) when is_binary(buffer) do
    parse_json_array_protocol(chunk, %{buffer: buffer, started?: true})
  end

  def parse_stream_protocol(chunk, state) do
    if json_array_protocol_start?(chunk, state) do
      state
      |> json_array_buffer()
      |> Kernel.<>(chunk)
      |> parse_json_array_protocol()
    else
      ReqLLM.Provider.parse_stream_protocol(chunk, state)
    end
  end

  def init_stream_state(model) do
    if gemini_3_or_later?(model), do: []
  end

  def init_stream_state(model, opts) when is_list(opts) do
    if InteractionsAPI.interactions_mode?(opts) do
      InteractionsAPI.init_stream_state(model, opts)
    else
      init_stream_state(model)
    end
  end

  def decode_stream_event(event, model, %{__api__: :interactions} = state) do
    InteractionsAPI.decode_stream_event(event, model, state)
  end

  def decode_stream_event(%{event: "done"}, _model, state), do: {[], state}
  def decode_stream_event(%{data: "[DONE]"}, _model, state), do: {[], state}

  def decode_stream_event(event, model, nil) do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stream_event(event, model, InteractionsAPI.init_stream_state(model))
    else
      {decode_stream_event(event, model), nil}
    end
  end

  def decode_stream_event(event, model, []) do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stream_event(event, model, InteractionsAPI.init_stream_state(model))
    else
      decode_generate_content_stream_event(event, model, [])
    end
  end

  def decode_stream_event(event, model, reversed_parts) do
    decode_generate_content_stream_event(event, model, reversed_parts)
  end

  defp decode_generate_content_stream_event(event, model, reversed_parts) do
    data =
      case event do
        %{data: data} -> data
        data -> data
      end

    {decode_stream_event(event, model), Enum.reverse(first_candidate_parts(data), reversed_parts)}
  end

  def flush_stream_state(_model, nil), do: {[], nil}

  def flush_stream_state(model, %{__api__: :interactions} = state) do
    InteractionsAPI.flush_stream_state(model, state)
  end

  def flush_stream_state(_model, reversed_parts) do
    case ToolHistory.replay_parts(reversed_parts) do
      nil -> {[], []}
      parts -> {[ReqLLM.StreamChunk.meta(%{google_tool_history: Enum.reverse(parts)})], []}
    end
  end

  def decode_stream_event(event, model) do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stateless_stream_event(event, model)
    else
      case event do
        %{data: data} when is_map(data) -> decode_google_event(data, model)
        data when is_map(data) -> decode_google_event(data, model)
        _ -> []
      end
    end
  end

  # Decode Google streaming events.
  #
  # Google's :streamGenerateContent endpoint returns JSON array format (not SSE) for 2.5 models.
  # This function handles both formats:
  # - SSE format: %{data: {...}}
  # - JSON array element: raw map from parsed JSON array
  defp decode_google_event(data, model) when is_map(data) do
    # Extract grounding metadata if present (for Google Search grounding)
    grounding_data = extract_grounding_metadata(data)
    provider_meta = if grounding_data, do: %{"google" => grounding_data}

    case data do
      %{
        "candidates" => [%{"content" => %{"parts" => parts}, "finishReason" => finish_reason} | _],
        "usageMetadata" => usage
      }
      when finish_reason != nil ->
        chunks = extract_chunks_from_parts(parts)

        meta =
          %{
            usage: convert_google_usage_for_streaming(usage),
            finish_reason: ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason),
            model: model.id,
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        chunks ++ [ReqLLM.StreamChunk.meta(meta)]

      %{
        "candidates" => [%{"content" => %{"parts" => parts}, "finishReason" => finish_reason} | _]
      }
      when finish_reason != nil ->
        chunks = extract_chunks_from_parts(parts)

        meta =
          %{
            finish_reason: ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason),
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        chunks ++ [ReqLLM.StreamChunk.meta(meta)]

      %{"candidates" => [%{"content" => %{"parts" => parts}} | _], "usageMetadata" => usage} ->
        chunks = extract_chunks_from_parts(parts)

        meta = %{
          usage: convert_google_usage_for_streaming(usage),
          model: model.id
        }

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        chunks ++ [ReqLLM.StreamChunk.meta(meta)]

      %{"candidates" => [%{"content" => %{"parts" => parts}} | _]} ->
        chunks = extract_chunks_from_parts(parts)

        if provider_meta do
          chunks ++ [ReqLLM.StreamChunk.meta(%{provider_meta: provider_meta})]
        else
          chunks
        end

      %{
        "candidates" => [%{"finishReason" => finish_reason} | _],
        "usageMetadata" => usage
      }
      when finish_reason != nil ->
        meta =
          %{
            usage: convert_google_usage_for_streaming(usage),
            finish_reason: ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason),
            model: model.id,
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        [ReqLLM.StreamChunk.meta(meta)]

      %{"candidates" => [%{"finishReason" => finish_reason} | _]}
      when finish_reason != nil ->
        meta =
          %{
            finish_reason: ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason),
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        [ReqLLM.StreamChunk.meta(meta)]

      %{"usageMetadata" => usage} ->
        meta = %{
          usage: convert_google_usage_for_streaming(usage),
          model: model.id,
          terminal?: true
        }

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        [ReqLLM.StreamChunk.meta(meta)]

      _ ->
        []
    end
  end

  defp json_array_protocol_start?(chunk, state) when state in [nil, ""] do
    chunk |> String.trim_leading() |> String.starts_with?("[")
  end

  defp json_array_protocol_start?(chunk, buffer) when is_binary(buffer) do
    (buffer <> chunk) |> String.trim_leading() |> String.starts_with?("[")
  end

  defp json_array_protocol_start?(_chunk, _state), do: false

  defp json_array_buffer(buffer) when is_binary(buffer), do: buffer
  defp json_array_buffer(_state), do: ""

  defp parse_json_array_protocol(data) do
    parse_json_array_protocol("", json_array_state(data, false))
  end

  defp parse_json_array_protocol(chunk, %{buffer: buffer} = state) do
    state = normalize_json_array_state(state)

    case drain_json_array_protocol(%{state | buffer: buffer <> chunk}, []) do
      {:ok, [], nil} -> {:ok, [], nil}
      {:ok, [], next_state} -> {:incomplete, {:json_array, next_state}}
      {:ok, events, nil} -> {:ok, events, nil}
      {:ok, events, next_state} -> {:ok, events, {:json_array, next_state}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp json_array_state(buffer, started?) do
    %{buffer: buffer, started?: started?, pending_events: []}
  end

  defp normalize_json_array_state(state) do
    Map.put_new(state, :pending_events, [])
  end

  defp drain_json_array_protocol(%{buffer: buffer, started?: false} = state, events) do
    case String.trim_leading(buffer) do
      "" ->
        {:ok, Enum.reverse(events), %{state | buffer: ""}}

      <<?[, rest::binary>> ->
        drain_json_array_protocol(%{state | buffer: rest, started?: true}, events)

      _other ->
        {:error, :invalid_json_array_stream}
    end
  end

  defp drain_json_array_protocol(%{buffer: buffer, started?: true} = state, events) do
    buffer = trim_json_array_element_prefix(buffer)

    case buffer do
      "" ->
        {:ok, Enum.reverse(events), %{state | buffer: ""}}

      <<?], rest::binary>> ->
        if String.trim_leading(rest) == "" do
          {:ok, complete_json_array_events(state, events), nil}
        else
          {:error, :invalid_json_array_stream}
        end

      _other ->
        parse_json_array_element(buffer, state, events)
    end
  end

  defp parse_json_array_element(buffer, state, events) do
    case take_complete_json_container(buffer) do
      {:ok, json, rest} ->
        decode_json_array_element(json, rest, state, events)

      :incomplete ->
        {:ok, Enum.reverse(events), %{state | buffer: buffer}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_json_array_element(json, rest, state, events) do
    case Jason.decode(json) do
      {:ok, event} when is_map(event) ->
        queue_json_array_event(event, rest, state, events)

      {:ok, _other} ->
        {:error, :invalid_json_array_stream}

      {:error, reason} ->
        {:error, {:invalid_json_array_stream, reason}}
    end
  end

  defp queue_json_array_event(event, rest, state, events) do
    wrapped_event = %{data: event}

    if json_array_terminal_event?(event) or state.pending_events != [] do
      pending_events = [wrapped_event | state.pending_events]
      drain_json_array_protocol(%{state | buffer: rest, pending_events: pending_events}, events)
    else
      drain_json_array_protocol(%{state | buffer: rest}, [wrapped_event | events])
    end
  end

  defp complete_json_array_events(state, events) do
    Enum.reverse(events) ++ Enum.reverse(state.pending_events)
  end

  defp json_array_terminal_event?(%{
         "candidates" => [%{"finishReason" => finish_reason} | _]
       })
       when finish_reason != nil,
       do: true

  defp json_array_terminal_event?(%{
         "candidates" => [%{"content" => %{"parts" => parts}} | _]
       })
       when is_list(parts) do
    false
  end

  defp json_array_terminal_event?(%{"usageMetadata" => _usage}), do: true

  defp json_array_terminal_event?(_event), do: false

  defp trim_json_array_element_prefix(buffer) do
    buffer
    |> String.trim_leading()
    |> drop_json_array_comma()
    |> String.trim_leading()
  end

  defp drop_json_array_comma(<<?,, rest::binary>>), do: rest
  defp drop_json_array_comma(buffer), do: buffer

  defp take_complete_json_container(<<?{, _rest::binary>> = buffer) do
    scan_json_container(buffer, buffer, 0, 0, false, false)
  end

  defp take_complete_json_container(<<?[, _rest::binary>> = buffer) do
    scan_json_container(buffer, buffer, 0, 0, false, false)
  end

  defp take_complete_json_container(_buffer), do: {:error, :invalid_json_array_stream}

  defp scan_json_container(_original, <<>>, _offset, _depth, _in_string?, _escaped?),
    do: :incomplete

  defp scan_json_container(original, <<_byte, rest::binary>>, offset, depth, true, true) do
    scan_json_container(original, rest, offset + 1, depth, true, false)
  end

  defp scan_json_container(original, <<?\\, rest::binary>>, offset, depth, true, false) do
    scan_json_container(original, rest, offset + 1, depth, true, true)
  end

  defp scan_json_container(original, <<?", rest::binary>>, offset, depth, true, false) do
    scan_json_container(original, rest, offset + 1, depth, false, false)
  end

  defp scan_json_container(original, <<_byte, rest::binary>>, offset, depth, true, false) do
    scan_json_container(original, rest, offset + 1, depth, true, false)
  end

  defp scan_json_container(original, <<?", rest::binary>>, offset, depth, false, false) do
    scan_json_container(original, rest, offset + 1, depth, true, false)
  end

  defp scan_json_container(original, <<byte, rest::binary>>, offset, depth, false, false)
       when byte in [?{, ?[] do
    scan_json_container(original, rest, offset + 1, depth + 1, false, false)
  end

  defp scan_json_container(original, <<byte, rest::binary>>, offset, depth, false, false)
       when byte in [?}, ?]] do
    case depth - 1 do
      0 ->
        length = offset + 1
        <<json::binary-size(^length), remaining::binary>> = original
        {:ok, json, remaining}

      next_depth when next_depth > 0 ->
        scan_json_container(original, rest, offset + 1, next_depth, false, false)

      _other ->
        {:error, :invalid_json_array_stream}
    end
  end

  defp scan_json_container(original, <<_byte, rest::binary>>, offset, depth, false, false) do
    scan_json_container(original, rest, offset + 1, depth, false, false)
  end

  defp extract_chunks_from_parts(parts) do
    parts
    |> Enum.flat_map(fn part ->
      cond do
        Map.has_key?(part, "text") ->
          text = Map.get(part, "text")

          signature = Map.get(part, "thoughtSignature")

          cond do
            Map.get(part, "thought", false) and text != "" ->
              meta = if signature, do: %{signature: signature}, else: %{}
              [ReqLLM.StreamChunk.thinking(text, meta)]

            signed_text_part?(part) ->
              [ReqLLM.StreamChunk.text(text, text_thought_signature_metadata(part))]

            text != "" ->
              [ReqLLM.StreamChunk.text(text)]

            true ->
              []
          end

        Map.has_key?(part, "functionCall") ->
          call = part["functionCall"]
          name = call["name"]
          args = call["args"] || %{}
          call_id = Map.get(call, "id", "call_#{System.unique_integer([:positive])}")
          meta = %{id: call_id}
          # Preserve thoughtSignature from Gemini response for consumers that
          # need to cache and round-trip it (e.g., OpenAI-compatible proxies)
          meta =
            case Map.get(part, "thoughtSignature") do
              nil -> meta
              sig -> Map.put(meta, :thought_signature, sig)
            end

          [ReqLLM.StreamChunk.tool_call(name, args, meta)]

        true ->
          []
      end
    end)
  end
end

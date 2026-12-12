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

  def parse_stream_protocol(chunk, {:json_array, %{buffer: _buffer} = state}) do
    parse_json_array_protocol(chunk, state)
  end

  def parse_stream_protocol(chunk, {:json_array, buffer}) when is_binary(buffer) do
    parse_json_array_protocol(chunk, %{buffer: buffer, started?: true})
  end

  def parse_stream_protocol(chunk, state) when is_binary(state) or is_nil(state) do
    data = (state || "") <> chunk

    if String.starts_with?(String.trim_leading(data), "[") do
      parse_json_array_protocol("", %{buffer: data, started?: false})
    else
      ReqLLM.Provider.parse_stream_protocol(chunk, state)
    end
  end

  def parse_stream_protocol(chunk, state), do: ReqLLM.Provider.parse_stream_protocol(chunk, state)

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

  def decode_stream_event(event, model, state) when state in [nil, []] do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stream_event(event, model, InteractionsAPI.init_stream_state(model))
    else
      {decode_content(event, model), remember_parts(event, state)}
    end
  end

  def decode_stream_event(event, model, reversed_parts) do
    {decode_stream_event(event, model), remember_parts(event, reversed_parts)}
  end

  defp remember_parts(_, nil), do: nil

  defp remember_parts(event, history) do
    data =
      case event do
        %{data: data} -> data
        _ -> event
      end

    Enum.reverse(first_candidate_parts(data), history)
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
      decode_content(event, model)
    end
  end

  defp decode_content(%{data: data}, model) when is_map(data),
    do: decode_google_event(data, model)

  defp decode_content(data, model) when is_map(data), do: decode_google_event(data, model)
  defp decode_content(_, _), do: []

  # Decode Google streaming events.
  #
  # Google's :streamGenerateContent endpoint returns JSON array format (not SSE) for 2.5 models.
  # This function handles both formats:
  # - SSE format: %{data: {...}}
  # - JSON array element: raw map from parsed JSON array
  defp decode_google_event(data, model) when is_map(data) do
    grounding = extract_grounding_metadata(data)

    candidate =
      case data do
        %{"candidates" => [first | _]} when is_map(first) -> first
        _ -> %{}
      end

    {chunks, has_parts?} =
      case candidate do
        %{"content" => %{"parts" => parts}} -> {extract_chunks_from_parts(parts), true}
        _ -> {[], false}
      end

    meta = event_usage(data, model) |> event_finish(candidate, has_parts?)

    meta =
      if grounding && (has_parts? or meta != %{}),
        do: Map.put(meta, :provider_meta, %{"google" => grounding}),
        else: meta

    if meta == %{}, do: chunks, else: chunks ++ [ReqLLM.StreamChunk.meta(meta)]
  end

  defp event_usage(%{"usageMetadata" => usage}, model),
    do: %{usage: convert_google_usage_for_streaming(usage), model: model.id}

  defp event_usage(_, _), do: %{}

  # Preserve the provider's original finishReason (and finishMessage, when
  # present) alongside the normalized value. Normalization collapses every
  # unrecognized reason (MALFORMED_FUNCTION_CALL, UNEXPECTED_TOOL_CALL,
  # OTHER, ...) into "error", which makes provider failures undiagnosable
  # downstream.
  defp event_finish(meta, %{"finishReason" => reason} = candidate, _) when not is_nil(reason) do
    message = candidate["finishMessage"]

    meta
    |> Map.put(:finish_reason, ReqLLM.Provider.FinishReason.normalize(:gemini, reason))
    |> Map.put(:finish_reason_raw, reason)
    |> Map.put(:terminal?, true)
    |> ReqLLM.Provider.Utils.maybe_put(:finish_message, if(is_binary(message), do: message))
  end

  defp event_finish(%{usage: _} = meta, _, false), do: Map.put(meta, :terminal?, true)
  defp event_finish(meta, _, _), do: meta

  defp parse_json_array_protocol(chunk, %{buffer: buffer} = state) do
    state = Map.put_new(state, :pending_events, [])

    case drain_json_array_protocol(%{state | buffer: buffer <> chunk}, []) do
      {:ok, events, nil} -> {:ok, events, nil}
      {:ok, [], next_state} -> {:incomplete, {:json_array, next_state}}
      {:ok, events, next_state} -> {:ok, events, {:json_array, next_state}}
      {:error, reason} -> {:error, reason}
    end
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

    if state.pending_events != [] or json_array_terminal_event?(event) do
      pending_events = [wrapped_event | state.pending_events]
      drain_json_array_protocol(%{state | buffer: rest, pending_events: pending_events}, events)
    else
      drain_json_array_protocol(%{state | buffer: rest}, [wrapped_event | events])
    end
  end

  defp complete_json_array_events(state, events) do
    Enum.reverse(events, Enum.reverse(state.pending_events))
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

  defp take_complete_json_container(<<start, _rest::binary>> = buffer) when start in [?{, ?[] do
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
    Enum.flat_map(parts, &part_chunks/1)
  end

  defp part_chunks(%{"text" => text} = part) do
    signature = part["thoughtSignature"]

    cond do
      Map.get(part, "thought", false) and text != "" ->
        [ReqLLM.StreamChunk.thinking(text, if(signature, do: %{signature: signature}, else: %{}))]

      signed_text_part?(part) ->
        [ReqLLM.StreamChunk.text(text, text_thought_signature_metadata(part))]

      text != "" ->
        [ReqLLM.StreamChunk.text(text)]

      true ->
        []
    end
  end

  defp part_chunks(%{"functionCall" => call} = part) do
    name = call["name"]
    args = call["args"] || %{}
    call_id = Map.get_lazy(call, "id", fn -> "call_#{System.unique_integer([:positive])}" end)

    meta =
      ReqLLM.Provider.Utils.maybe_put(
        %{id: call_id},
        :thought_signature,
        part["thoughtSignature"]
      )

    [ReqLLM.StreamChunk.tool_call(name, args, meta)]
  end

  defp part_chunks(part) when is_map(part), do: []
  defp part_chunks(part), do: raise(BadMapError, term: part)
end

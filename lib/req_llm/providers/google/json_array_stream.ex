defmodule ReqLLM.Providers.Google.JsonArrayStream do
  @moduledoc false

  @type parse_result ::
          {:ok, [map()], {:json_array, map()} | nil}
          | {:incomplete, {:json_array, map()}}
          | {:error, term()}

  @spec json_array_protocol_start?(String.t(), term()) :: boolean()
  def json_array_protocol_start?(chunk, state) when state in [nil, ""] do
    chunk |> String.trim_leading() |> String.starts_with?("[")
  end

  def json_array_protocol_start?(chunk, buffer) when is_binary(buffer) do
    (buffer <> chunk) |> String.trim_leading() |> String.starts_with?("[")
  end

  def json_array_protocol_start?(_chunk, _state), do: false

  @spec json_array_buffer(term()) :: String.t()
  def json_array_buffer(buffer) when is_binary(buffer), do: buffer
  def json_array_buffer(_state), do: ""

  @spec parse_json_array_protocol(binary()) :: parse_result()
  def parse_json_array_protocol(data) do
    parse_json_array_protocol("", json_array_state(data, false))
  end

  @spec parse_json_array_protocol(binary(), map()) :: parse_result()
  def parse_json_array_protocol(chunk, %{buffer: buffer} = state) do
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
end

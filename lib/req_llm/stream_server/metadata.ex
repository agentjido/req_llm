defmodule ReqLLM.StreamServer.Metadata do
  @moduledoc false

  # Synthesizes a partial assistant `%Message{}` from the accumulated stream
  # chunks for OTel content capture (`gen_ai.output.messages`). The canonical
  # response message — with reasoning_details, provider metadata, and object
  # extraction — is still built by `ReqLLM.Provider.Defaults.ResponseBuilder`
  # from the full chunk list. Reasoning is intentionally `nil` here because
  # OTel content capture redacts reasoning text anyway.
  defp finalize_message_metadata(state) do
    case ReqLLM.Provider.ChunkAccumulator.finalize_message(state.message_acc) do
      nil -> state
      message -> %{state | metadata: Map.put(state.metadata, :message, message)}
    end
  end

  @spec extract_final_metadata(ReqLLM.StreamServer.t()) :: map()
  def extract_final_metadata(state) do
    meta =
      state.metadata
      |> Map.put(:status, state.http_status)
      |> Map.put(:headers, state.headers)
      |> maybe_put_request_id(state.telemetry)
      |> normalize_public_stream_finish_reason()

    cleanly_terminated? =
      state.terminated? or Map.get(state.metadata, :terminal?) == true

    meta =
      if cleanly_terminated? do
        Map.put_new(meta, :finish_reason, :stop)
      else
        Map.put_new(meta, :finish_reason, :incomplete)
      end

    Map.delete(meta, :terminal?)
  end

  @spec error_metadata(ReqLLM.StreamServer.t(), term()) :: map()
  def error_metadata(state, reason) do
    state
    |> extract_final_metadata()
    |> Map.put(:finish_reason, :error)
    |> Map.put(:error, reason)
  end

  @spec maybe_emit_stream_stop(ReqLLM.StreamServer.t(), atom() | String.t()) ::
          ReqLLM.StreamServer.t()
  def maybe_emit_stream_stop(%{telemetry: nil} = state, _finish_reason), do: state

  # Partial assistant messages are attached on stream stop only — not on
  # exception. This matches the OTel GenAI spec: errors do not populate
  # `gen_ai.output.messages` because the response is not well-formed.
  def maybe_emit_stream_stop(%{telemetry: telemetry} = state, finish_reason) do
    state = finalize_message_metadata(state)
    usage = state.metadata[:usage]

    telemetry =
      ReqLLM.Telemetry.stop_request(
        telemetry,
        state.metadata,
        finish_reason: normalize_telemetry_stream_finish_reason(finish_reason),
        http_status: state.http_status,
        usage: usage,
        builtin_tool_timing: state.builtin_tool_timing,
        emit_token_usage?: is_map(usage)
      )

    %{state | telemetry: telemetry}
  end

  @spec maybe_emit_stream_exception(ReqLLM.StreamServer.t(), term()) :: ReqLLM.StreamServer.t()
  def maybe_emit_stream_exception(%{telemetry: nil} = state, _reason), do: state

  def maybe_emit_stream_exception(%{telemetry: telemetry} = state, reason) do
    usage = state.metadata[:usage]

    telemetry =
      ReqLLM.Telemetry.exception_request(telemetry, reason,
        http_status: state.http_status,
        usage: usage,
        builtin_tool_timing: state.builtin_tool_timing,
        emit_token_usage?: is_map(usage)
      )

    %{state | telemetry: telemetry}
  end

  defp maybe_put_request_id(meta, nil), do: meta

  defp maybe_put_request_id(meta, telemetry), do: Map.put(meta, :request_id, telemetry.request_id)

  defp normalize_public_stream_finish_reason(%{finish_reason: "stop"} = meta),
    do: %{meta | finish_reason: :stop}

  defp normalize_public_stream_finish_reason(%{finish_reason: "length"} = meta),
    do: %{meta | finish_reason: :length}

  defp normalize_public_stream_finish_reason(%{finish_reason: "cancelled"} = meta),
    do: %{meta | finish_reason: :cancelled}

  defp normalize_public_stream_finish_reason(%{finish_reason: "incomplete"} = meta),
    do: %{meta | finish_reason: :incomplete}

  defp normalize_public_stream_finish_reason(meta), do: meta

  @telemetry_finish_reasons %{
    "stop" => :stop,
    "completed" => :stop,
    "end_turn" => :stop,
    "length" => :length,
    "max_tokens" => :length,
    "max_output_tokens" => :length,
    "tool_calls" => :tool_calls,
    "tool_use" => :tool_calls,
    "content_filter" => :content_filter,
    "error" => :error,
    "cancelled" => :cancelled,
    "incomplete" => :incomplete
  }

  defp normalize_telemetry_stream_finish_reason(finish_reason) when is_binary(finish_reason),
    do: Map.get(@telemetry_finish_reasons, finish_reason, :unknown)

  defp normalize_telemetry_stream_finish_reason(finish_reason), do: finish_reason
end

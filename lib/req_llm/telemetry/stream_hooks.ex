defmodule ReqLLM.Telemetry.StreamHooks do
  @moduledoc false

  alias ReqLLM.StreamServer.Message

  @doc false
  @spec retry_event(map() | nil, [map()], map()) :: [map()]
  def retry_event(nil, pending_retry_events, retry), do: [retry | pending_retry_events]

  def retry_event(telemetry, pending_retry_events, retry) do
    ReqLLM.Telemetry.retry_request(telemetry, retry)
    pending_retry_events
  end

  @doc false
  @spec drain_retry_events(map() | nil, [map()]) :: []
  def drain_retry_events(telemetry, pending_retry_events) do
    pending_retry_events
    |> Enum.reverse()
    |> Enum.each(&ReqLLM.Telemetry.retry_request(telemetry, &1))

    []
  end

  # Partial assistant messages are attached on stream stop only — not on
  # exception. This matches the OTel GenAI spec: errors do not populate
  # `gen_ai.output.messages` because the response is not well-formed.
  @doc false
  @spec stop(map() | nil, map(), ReqLLM.Provider.ChunkAccumulator.t(), term(), keyword()) ::
          {map() | nil, map()}
  def stop(nil, metadata, _message_acc, _finish_reason, _facts), do: {nil, metadata}

  def stop(telemetry, metadata, message_acc, finish_reason, facts) do
    metadata = Message.finalize_metadata(metadata, message_acc)
    {ReqLLM.Telemetry.stop_stream(telemetry, metadata, finish_reason, facts), metadata}
  end

  @doc false
  @spec exception(map() | nil, term(), map(), keyword()) :: map() | nil
  def exception(nil, _reason, _metadata, _facts), do: nil

  def exception(telemetry, reason, metadata, facts) do
    ReqLLM.Telemetry.exception_stream(telemetry, reason, metadata, facts)
  end

  @doc false
  @spec put_request_id(map(), map() | nil) :: map()
  def put_request_id(meta, nil), do: meta
  def put_request_id(meta, telemetry), do: Map.put(meta, :request_id, telemetry.request_id)
end

defmodule Plumbline.Api.StreamServerTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.StreamServer do
    @function await_metadata: 1
    @function child_spec: 1
    @function next: 1
    @spec attach_http_task(server(), pid()) :: :ok
    @spec await_metadata(server(), timeout()) :: {:error, any()} | {:ok, map()}
    @spec cancel(server()) :: :ok
    @spec http_event(server(), term()) :: :ok
    @spec next(server(), non_neg_integer()) ::
            :halt | {:error, any()} | {:ok, ReqLLM.StreamChunk.t()}
    @spec set_fixture_context(server(), ReqLLM.Streaming.Fixtures.HTTPContext.t(), any()) :: :ok
    @spec set_telemetry_context(server(), map()) :: :ok
    @spec start_link(keyword()) :: GenServer.on_start()
    @struct blocked_http_event: :optional,
            builtin_tool_timing: :optional,
            canonical_json: :optional,
            canonical_stream?: :optional,
            completion_cleanup_after: :optional,
            completion_cleanup_timer: :optional,
            completion_cleanup_token: :optional,
            consumer_refs: :optional,
            decoder: :optional,
            fixture_backend: :optional,
            fixture_path: :optional,
            fixture_saved?: :optional,
            headers: :optional,
            high_watermark: :optional,
            http_context: :optional,
            http_status: :optional,
            http_task: :optional,
            message_acc: :optional,
            metadata: :optional,
            metadata_delivered?: :optional,
            model: :optional,
            object_acc: :optional,
            object_json_mode?: :optional,
            pending_http_calls: :optional,
            pending_http_events: :optional,
            pending_http_exit: :optional,
            pending_retry_events: :optional,
            pricing_context: :optional,
            provider_mod: :optional,
            queue: :optional,
            raw_bytes: :optional,
            raw_iodata: :optional,
            status: :optional,
            stream_idle_timeout: :optional,
            stream_idle_timeout_timer: :optional,
            stream_idle_timeout_token: :optional,
            stream_requested?: :optional,
            telemetry: :optional,
            telemetry_pending?: :optional,
            terminal_delivered?: :optional,
            terminated?: :optional,
            total_timeout: :optional,
            total_timeout_deadline: :optional,
            total_timeout_timer: :optional,
            total_timeout_token: :optional,
            transport_cancel: :optional,
            waiting_callers: :optional
    @type server() :: GenServer.server()
    @type status() :: :done | :init | :streaming | {:error, any()}
    @type t() :: %ReqLLM.StreamServer{
            blocked_http_event: nil | {GenServer.from(), term()},
            builtin_tool_timing: map(),
            canonical_json: term(),
            canonical_stream?: boolean(),
            completion_cleanup_after: integer() | nil,
            completion_cleanup_timer: nil | reference(),
            completion_cleanup_token: nil | reference(),
            consumer_refs: MapSet.t(reference()),
            decoder: ReqLLM.Streaming.Decoder.t(),
            fixture_backend: module(),
            fixture_path: String.t() | nil,
            fixture_saved?: boolean(),
            headers: [{String.t(), String.t()}],
            high_watermark: pos_integer(),
            http_context: ReqLLM.Streaming.Fixtures.HTTPContext.t() | nil,
            http_status: integer() | nil,
            http_task: nil | pid(),
            message_acc: ReqLLM.Provider.ChunkAccumulator.t() | nil,
            metadata: map(),
            metadata_delivered?: boolean(),
            model: LLMDB.Model.t(),
            object_acc: iodata(),
            object_json_mode?: boolean(),
            pending_http_calls: :queue.queue({GenServer.from(), term()}),
            pending_http_events: [term()],
            pending_http_exit: term(),
            pending_retry_events: [map()],
            pricing_context: keyword() | map() | nil,
            provider_mod: module(),
            queue: :queue.queue(ReqLLM.StreamChunk.t()),
            raw_bytes: non_neg_integer(),
            raw_iodata: iodata(),
            status: status(),
            stream_idle_timeout: nil | timeout(),
            stream_idle_timeout_timer: nil | reference(),
            stream_idle_timeout_token: nil | reference(),
            stream_requested?: boolean(),
            telemetry: ReqLLM.Telemetry.context() | nil,
            telemetry_pending?: boolean(),
            terminal_delivered?: boolean(),
            terminated?: boolean(),
            total_timeout: timeout(),
            total_timeout_deadline: ReqLLM.TimeoutBudget.deadline() | timeout(),
            total_timeout_timer: nil | reference(),
            total_timeout_token: nil | reference(),
            transport_cancel: (-> any()) | nil,
            waiting_callers: [waiting_caller()]
          }
    @type waiting_caller() :: %{
            from: GenServer.from(),
            type: :metadata | :next,
            token: reference(),
            timer: nil | reference(),
            timeout: timeout()
          }
  end
end

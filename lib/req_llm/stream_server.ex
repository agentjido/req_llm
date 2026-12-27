defmodule ReqLLM.StreamServer do
  @moduledoc """
  GenServer that manages streaming LLM sessions with backpressure.

  StreamServer acts as a bridge between HTTP streaming clients (like FinchClient)
  and consumers, providing:

  - Protocol and provider decoding through the pure streaming decoder
  - Token queuing with configurable backpressure
  - Completion detection and metadata extraction
  - Clean error handling and resource cleanup

  ## Architecture

  The StreamServer receives HTTP events via synchronous GenServer.call/2, which
  enables natural backpressure - if the consumer queue is full, HTTP events are
  delayed until the queue drains. This prevents memory issues from fast producers
  overwhelming slow consumers.

  ## Usage

      # Start a streaming session
      {:ok, server} = StreamServer.start_link(
        provider_mod: ReqLLM.Providers.OpenAI,
        model: %LLMDB.Model{...}
      )

      # Attach HTTP task for monitoring
      StreamServer.attach_http_task(server, http_task_pid)

      # Consumer loop
      case StreamServer.next(server) do
        {:ok, chunk} -> handle_chunk(chunk)
        :halt -> handle_completion()
        {:error, reason} -> handle_error(reason)
      end

  ## State Management

  The server maintains state for:

  - `provider_mod`: Provider module recorded at session startup
  - `model`: ReqLLM.Model struct for provider context
  - `decoder`: Pure protocol and provider decoding state
  - `queue`: Token chunks awaiting consumer retrieval
  - `status`: Current session status (`:init`, `:streaming`, `:done`, `{:error, reason}`)
  - `http_task`: HTTP task reference for monitoring
  - `consumer_refs`: Set of consumer process references
  - `fixture_path`: Optional path for fixture capture
  - `metadata`: Final metadata when streaming completes
  - `high_watermark`: Queue size limit for backpressure (default 500)

  ## Backpressure

  When the number of decoded public chunks in the internal queue reaches
  `high_watermark`, the server delays replying to the producing
  `{:http_event, {:data, _}}` call until consumers drain the queue below the
  watermark via `next/2`. Each transport data event is processed atomically, so
  one event that decodes to multiple chunks can exceed the watermark by the
  chunks from that event. No later transport event is acknowledged or processed
  while the producer is suspended. Before telemetry setup completes, the first
  data event is held so its decoded chunk count can be evaluated against the
  watermark instead of estimating capacity from raw transport reads.
  """

  use GenServer

  alias ReqLLM.RequestPlan
  alias ReqLLM.StreamChunk
  alias ReqLLM.Streaming.Decoder
  alias ReqLLM.Streaming.Failure
  alias ReqLLM.StreamServer.Chunks
  alias ReqLLM.StreamServer.Metadata
  alias ReqLLM.StreamServer.Timers

  require Logger
  require ReqLLM.Debug, as: Debug

  @type server :: GenServer.server()
  @type status :: :init | :streaming | :done | {:error, any()}

  defstruct [
    :provider_mod,
    :model,
    :pricing_context,
    :http_task,
    :fixture_path,
    :fixture_backend,
    :http_context,
    :canonical_json,
    :decoder,
    :transport_cancel,
    :telemetry,
    :pending_http_exit,
    pending_http_events: [],
    pending_retry_events: [],
    telemetry_pending?: false,
    canonical_stream?: false,
    queue: :queue.new(),
    status: :init,
    consumer_refs: MapSet.new(),
    metadata: %{},
    stream_requested?: false,
    metadata_delivered?: false,
    terminal_delivered?: false,
    completion_cleanup_after: 30_000,
    completion_cleanup_timer: nil,
    completion_cleanup_token: nil,
    total_timeout: :infinity,
    total_timeout_deadline: :infinity,
    total_timeout_timer: nil,
    total_timeout_token: nil,
    stream_idle_timeout: nil,
    stream_idle_timeout_timer: nil,
    stream_idle_timeout_token: nil,
    high_watermark: 500,
    headers: [],
    http_status: nil,
    blocked_http_event: nil,
    pending_http_calls: :queue.new(),
    waiting_callers: [],
    object_json_mode?: false,
    object_acc: [],
    fixture_saved?: false,
    raw_iodata: [],
    raw_bytes: 0,
    terminated?: false,
    message_acc: nil,
    # Per-call wall-clock timestamps for server-side builtin tool
    # invocations. Populated as `response.output_item.added` /
    # `response.output_item.done` SSE events arrive (for builtin segment
    # types). Surfaced to the `[:req_llm, :request, :stop]` event so the
    # OTel bridge can emit `gen_ai.execute_tool` child spans with
    # measured durations. Keyed by call id, values are
    # `%{start_unix_nano: integer, end_unix_nano: integer}`.
    builtin_tool_timing: %{}
  ]

  @type waiting_caller :: %{
          from: GenServer.from(),
          type: :next | :metadata,
          token: reference(),
          timer: reference() | nil,
          timeout: timeout()
        }

  @type t :: %__MODULE__{
          provider_mod: module(),
          model: LLMDB.Model.t(),
          pricing_context: map() | keyword() | nil,
          http_task: pid() | nil,
          fixture_path: String.t() | nil,
          fixture_backend: module(),
          http_context: ReqLLM.Streaming.Fixtures.HTTPContext.t() | nil,
          canonical_json: term(),
          decoder: %Decoder{
            provider_mod: module(),
            model: LLMDB.Model.t(),
            protocol_parser: (binary(), term() -> term()),
            provider_opts: keyword()
          },
          transport_cancel: (-> any()) | nil,
          telemetry: ReqLLM.Telemetry.context() | nil,
          pending_http_exit: term(),
          pending_http_events: [term()],
          pending_retry_events: [map()],
          telemetry_pending?: boolean(),
          canonical_stream?: boolean(),
          queue: :queue.queue(StreamChunk.t()),
          status: status(),
          consumer_refs: MapSet.t(reference()),
          metadata: map(),
          stream_requested?: boolean(),
          metadata_delivered?: boolean(),
          terminal_delivered?: boolean(),
          completion_cleanup_after: integer() | nil,
          completion_cleanup_timer: reference() | nil,
          completion_cleanup_token: reference() | nil,
          total_timeout: timeout(),
          total_timeout_deadline: timeout() | %{timeout: pos_integer(), expires_at: integer()},
          total_timeout_timer: reference() | nil,
          total_timeout_token: reference() | nil,
          stream_idle_timeout: timeout() | nil,
          stream_idle_timeout_timer: reference() | nil,
          stream_idle_timeout_token: reference() | nil,
          high_watermark: pos_integer(),
          headers: [{String.t(), String.t()}],
          http_status: integer() | nil,
          blocked_http_event: {GenServer.from(), term()} | nil,
          pending_http_calls: :queue.queue({GenServer.from(), term()}),
          waiting_callers: [waiting_caller()],
          object_json_mode?: boolean(),
          object_acc: iodata(),
          fixture_saved?: boolean(),
          raw_iodata: iodata(),
          raw_bytes: non_neg_integer(),
          terminated?: boolean(),
          message_acc: ReqLLM.Provider.ChunkAccumulator.t() | nil,
          builtin_tool_timing: map()
        }

  @doc """
  Start a StreamServer with the given options.

  ## Options

    * `:provider_mod` - Provider module implementing ReqLLM.Provider behavior (required)
    * `:model` - ReqLLM.Model struct (required)
    * `:fixture_path` - Optional path for fixture capture
    * `:high_watermark` - Positive decoded public-chunk queue bound for backpressure
      (default: 500)

  ## Examples

      {:ok, server} = ReqLLM.StreamServer.start_link(
        provider_mod: ReqLLM.Providers.OpenAI,
        model: %LLMDB.Model{provider: :openai, name: "gpt-4o"}
      )

  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    provider_mod = Keyword.fetch!(opts, :provider_mod)
    model = Keyword.fetch!(opts, :model)
    high_watermark = validate_high_watermark!(Keyword.get(opts, :high_watermark, 500))

    canonical_stream? = Keyword.get(opts, :canonical_stream?, false)

    state = %__MODULE__{
      provider_mod: provider_mod,
      model: model,
      pricing_context: Keyword.get(opts, :pricing_context),
      decoder: Decoder.new(opts),
      message_acc: ReqLLM.Provider.ChunkAccumulator.new(),
      fixture_path: Keyword.get(opts, :fixture_path),
      fixture_backend: Keyword.get(opts, :fixture_backend, ReqLLM.Step.Fixture.Backend),
      completion_cleanup_after:
        Keyword.get(
          opts,
          :completion_cleanup_after,
          Application.get_env(:req_llm, :stream_completion_cleanup_after, 30_000)
        ),
      total_timeout: Keyword.get(opts, :total_timeout, :infinity),
      total_timeout_deadline:
        Keyword.get(opts, :total_timeout_deadline, Keyword.get(opts, :total_timeout, :infinity)),
      stream_idle_timeout: Keyword.get(opts, :stream_idle_timeout),
      high_watermark: high_watermark,
      canonical_stream?: canonical_stream?
    }

    GenServer.start_link(__MODULE__, state, opts)
  end

  @doc """
  Get the next chunk from the stream with optional timeout.

  Blocks until a chunk is available or the stream completes/errors.
  Returns `:halt` when the stream is complete.

  ## Parameters

    * `server` - StreamServer process
    * `timeout` - Maximum time without semantic stream progress, or `:infinity`

  ## Returns

    * `{:ok, chunk}` - Next StreamChunk
    * `:halt` - Stream is complete
    * `{:error, reason}` - Error occurred

  ## Examples

      case ReqLLM.StreamServer.next(server) do
        {:ok, %ReqLLM.StreamChunk{type: :content, text: text}} ->
          IO.write(text)
          next(server)

        :halt ->
          :ok

        {:error, reason} ->
          Logger.error("Stream error: " <> inspect(reason))
      end

  """
  @spec next(server(), non_neg_integer()) :: {:ok, StreamChunk.t()} | :halt | {:error, any()}
  def next(server, timeout \\ 30_000) do
    GenServer.call(server, {:next, timeout}, :infinity)
  end

  @doc """
  Cancel the streaming session and cleanup resources.

  Stops the HTTP task if running and terminates the server.

  ## Parameters

    * `server` - StreamServer process

  ## Examples

      ReqLLM.StreamServer.cancel(server)

  """
  @spec cancel(server()) :: :ok
  def cancel(server) do
    GenServer.call(server, :cancel)
  catch
    :exit, {:noproc, {GenServer, :call, [^server, :cancel, _timeout]}} -> :ok
    :exit, {:normal, {GenServer, :call, [^server, :cancel, _timeout]}} -> :ok
  end

  @doc false
  @spec monitor_consumer(server(), pid()) :: :ok
  def monitor_consumer(server, consumer_pid) when is_pid(consumer_pid) do
    GenServer.call(server, {:monitor_consumer, consumer_pid})
  end

  @doc false
  @spec start_stream(server(), RequestPlan.t(), ReqLLM.Context.t()) ::
          {:ok, pid(), any(), any()} | {:error, term()}
  def start_stream(server, %RequestPlan{} = plan, %ReqLLM.Context{} = context) do
    GenServer.call(server, {:start_stream, plan, context}, :infinity)
  end

  @doc false
  @spec start_http(server(), module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
          {:ok, pid(), any(), any()} | {:error, term()}
  def start_http(server, provider_module, model, context, opts, finch_name \\ ReqLLM.Finch) do
    transport =
      if Keyword.get(opts, :stream_transport) == :websocket, do: :websocket, else: :finch

    operation = Keyword.get(opts, :operation, :chat)

    opts =
      if finch_name == ReqLLM.Finch, do: opts, else: Keyword.put(opts, :finch_name, finch_name)

    with {:ok, plan} <-
           RequestPlan.from_resolved_stream(model, operation, provider_module, opts, transport) do
      start_stream(server, plan, context)
    end
  end

  @doc false
  @spec start_in_process(server(), module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
          {:ok, pid(), nil, map()} | {:error, term()}
  def start_in_process(server, provider_module, model, context, opts) do
    operation = Keyword.get(opts, :operation, :chat)

    with {:ok, plan} <-
           RequestPlan.from_resolved_stream(
             model,
             operation,
             provider_module,
             opts,
             :in_process
           ) do
      start_stream(server, plan, context)
    end
  end

  @doc """
  Attach an HTTP task to the server for monitoring.

  The server will monitor the task and handle cleanup if it crashes.

  ## Parameters

    * `server` - StreamServer process
    * `task_pid` - HTTP task process ID

  ## Examples

      task = Task.async(fn -> Finch.stream(...) end)
      ReqLLM.StreamServer.attach_http_task(server, task.pid)

  """
  @spec attach_http_task(server(), pid()) :: :ok
  def attach_http_task(server, task_pid) do
    GenServer.call(server, {:attach_http_task, task_pid})
  end

  @doc """
  Forward an HTTP event to the server for processing.

  This is the primary interface for HTTP clients to deliver streaming events.
  Provides backpressure through synchronous GenServer.call.

  ## Parameters

    * `server` - StreamServer process
    * `event` - HTTP event tuple: `{:status, integer()}`, `{:headers, list()}`,
                `{:data, binary()}`, `:done`, or `{:error, term()}`

  ## Examples

      ReqLLM.StreamServer.http_event(server, {:status, 200})
      ReqLLM.StreamServer.http_event(server, {:headers, [{"content-type", "text/event-stream"}]})
      ReqLLM.StreamServer.http_event(server, {:data, "data: {...}\\n\\n"})
      ReqLLM.StreamServer.http_event(server, :done)

  """
  @spec http_event(server(), term()) :: :ok
  def http_event(server, event) do
    GenServer.call(server, {:http_event, event}, :infinity)
  end

  @doc false
  @spec in_process_event(server(), term()) :: :ok
  def in_process_event(server, event) do
    GenServer.call(server, {:http_event, normalize_in_process_event(event)}, :infinity)
  end

  @doc """
  Set HTTP context and canonical JSON for fixture capture.

  This is called by the streaming pipeline to provide the HTTP metadata
  and request data needed for fixture capture.

  ## Parameters

    * `server` - StreamServer process
    * `http_context` - HTTPContext struct with request/response metadata
    * `canonical_json` - The request body as JSON for fixture saving

  ## Examples

      ReqLLM.StreamServer.set_fixture_context(server, http_context, request_json)

  """
  @spec set_fixture_context(server(), ReqLLM.Streaming.Fixtures.HTTPContext.t(), any()) :: :ok
  def set_fixture_context(server, http_context, canonical_json) do
    GenServer.call(server, {:set_fixture_context, http_context, canonical_json})
  end

  @doc """
  Sets streaming telemetry context for the current stream.
  """
  @spec set_telemetry_context(server(), map()) :: :ok
  def set_telemetry_context(server, telemetry_context) do
    GenServer.call(server, {:set_telemetry_context, telemetry_context})
  end

  @doc false
  @spec retry_event(server(), map()) :: :ok
  def retry_event(server, retry) do
    GenServer.cast(server, {:retry_event, retry})
  end

  @doc """
  Block until metadata is available from the completed stream.

  ## Parameters

    * `server` - StreamServer process
    * `timeout` - Maximum time to wait in milliseconds (default: 30_000)

  ## Returns

    * `{:ok, metadata}` - Final stream metadata
    * `{:error, :timeout}` - Metadata was not available before the timeout

  Failed streams return `{:ok, metadata}` with `:finish_reason` set to `:error`
  and the structured failure under `:error`.

  ## Finish reason

  `:finish_reason` holds the value from the provider's stream decoder.
  ReqLLM applies these rules.

    * the strings `"stop"`, `"length"`, `"cancelled"` and `"incomplete"` become
      the atoms `:stop`, `:length`, `:cancelled` and `:incomplete`
    * a stream that ends cleanly without a finish reason reports `:stop`, and one
      that ends without terminating reports `:incomplete`
    * a failed stream reports `:error`

  Other values stay unchanged. For example, some decoders send `"tool_calls"`,
  `"tool_use"` or `"content_filter"`. Use `ReqLLM.StreamResponse.finish_reason/1`
  to get the normalized atom.

  ## Examples

      case ReqLLM.StreamServer.await_metadata(server, 10_000) do
        {:ok, metadata} ->
          IO.puts("Tokens used: " <> inspect(metadata[:usage][:total_tokens]))
        {:error, :timeout} ->
          IO.puts("Metadata not available yet")
      end

  """
  @spec await_metadata(server(), timeout()) :: {:ok, map()} | {:error, any()}
  def await_metadata(server, timeout \\ 30_000)
      when timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
    GenServer.call(server, {:await_metadata, timeout}, :infinity)
  end

  ## GenServer Callbacks

  @impl GenServer
  def init(state) do
    Process.flag(:trap_exit, true)

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:monitor_consumer, consumer_pid}, _from, state) do
    ref = Process.monitor(consumer_pid)
    {:reply, :ok, %{state | consumer_refs: MapSet.put(state.consumer_refs, ref)}}
  end

  @impl GenServer
  def handle_call({:http_event, event}, from, %{blocked_http_event: nil} = state) do
    {reply, new_state} = apply_http_event(event, state)
    finish_http_event_call(event, from, reply, new_state)
  end

  @impl GenServer
  def handle_call({:http_event, event}, from, state) do
    pending_http_calls = :queue.in({from, event}, state.pending_http_calls)
    {:noreply, %{state | pending_http_calls: pending_http_calls}}
  end

  @impl GenServer
  def handle_call({:next, timeout}, from, state) do
    state = Timers.cancel_completion_cleanup(%{state | stream_requested?: true})

    case dequeue_chunk(state) do
      {:ok, chunk, new_state} ->
        reply_with_lifecycle({:ok, chunk}, resume_http_event_callers(new_state))

      {:empty, new_state} ->
        case state.status do
          :done ->
            terminal_state = %{new_state | terminal_delivered?: true}

            case Timers.finalize_lifecycle(terminal_state) do
              {:stop, final_state} -> {:stop, :normal, :halt, final_state}
              {:continue, final_state} -> {:reply, :halt, final_state}
            end

          {:error, reason} ->
            terminal_state = %{new_state | terminal_delivered?: true}

            case Timers.finalize_lifecycle(terminal_state) do
              {:stop, final_state} -> {:stop, :normal, {:error, reason}, final_state}
              {:continue, final_state} -> {:reply, {:error, reason}, final_state}
            end

          _ ->
            {:noreply, register_waiting_caller(new_state, from, :next, timeout)}
        end
    end
  end

  @impl GenServer
  def handle_call(:cancel, _from, state) do
    new_state =
      state
      |> finalize_cancelled_stream()
      |> reply_to_waiting_callers()
      |> cleanup_resources()

    {:stop, :normal, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:start_stream, plan, context}, _from, state) do
    opts = plan.options
    defer_events? = Keyword.get(opts, :defer_http_events_until_telemetry?, false)

    streamer_opts =
      Keyword.drop(opts, [:defer_http_events_until_telemetry?, :completion_cleanup_after])

    case start_transport(plan, context, streamer_opts, self()) do
      {:ok, task_pid, cancel, http_context, canonical_json} ->
        Process.monitor(task_pid)

        new_state = %{
          state
          | http_task: task_pid,
            transport_cancel: cancel,
            status: :streaming,
            http_context: http_context,
            canonical_json: canonical_json,
            object_json_mode?: object_json_mode?(plan.model, canonical_json),
            object_acc: [],
            pending_http_events: [],
            telemetry_pending?: defer_events?
        }

        {:reply, {:ok, task_pid, http_context, canonical_json}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_call({:attach_http_task, task_pid}, _from, state) do
    Process.monitor(task_pid)
    new_state = %{state | http_task: task_pid, status: :streaming}
    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:set_fixture_context, http_context, canonical_json}, _from, state) do
    is_google = state.model.provider == :google

    json_mode? =
      is_google and
        get_in(canonical_json, ["generationConfig", "responseMimeType"]) == "application/json"

    new_state = %{
      state
      | http_context: http_context,
        canonical_json: canonical_json,
        object_json_mode?: json_mode?,
        object_acc: []
    }

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:set_telemetry_context, telemetry_context}, _from, state) do
    new_state =
      state
      |> Map.put(:telemetry, telemetry_context)
      |> Timers.start_timeout_budgets()
      |> drain_pending_retry_events()
      |> drain_pending_http_events()
      |> resume_http_event_callers()

    case Timers.finalize_lifecycle(new_state) do
      {:stop, final_state} -> {:stop, :normal, :ok, final_state}
      {:continue, final_state} -> {:reply, :ok, final_state}
    end
  end

  @impl GenServer
  def handle_call({:await_metadata, _timeout}, _from, %{status: :done} = state) do
    reply_with_metadata(state)
  end

  def handle_call({:await_metadata, _timeout}, _from, %{status: {:error, _reason}} = state) do
    reply_with_metadata(state)
  end

  def handle_call({:await_metadata, timeout}, from, state) do
    {:noreply, register_waiting_caller(state, from, :metadata, timeout)}
  end

  @impl GenServer
  def handle_cast({:retry_event, retry}, %{telemetry: nil} = state) do
    {:noreply, %{state | pending_retry_events: [retry | state.pending_retry_events]}}
  end

  def handle_cast({:retry_event, retry}, state) do
    ReqLLM.Telemetry.retry_request(state.telemetry, retry)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({ref, _result}, state) when is_reference(ref) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:caller_timeout, token}, state) do
    case pop_waiting_caller(state, token) do
      {nil, new_state} ->
        {:noreply, new_state}

      {%{from: from, type: _type}, new_state} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, new_state}
    end
  end

  @impl GenServer
  def handle_info({:timeout_budget, :total, token}, %{total_timeout_token: token} = state) do
    handle_timeout_budget(state, :total, state.total_timeout)
  end

  def handle_info(
        {:timeout_budget, :stream_idle, token},
        %{stream_idle_timeout_token: token} = state
      ) do
    handle_timeout_budget(state, :stream_idle, state.stream_idle_timeout)
  end

  def handle_info({:timeout_budget, _kind, _token}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:EXIT, pid, reason}, %{http_task: pid, telemetry_pending?: true} = state) do
    {:noreply, store_pending_http_exit(state, reason)}
  end

  @impl GenServer
  def handle_info({:EXIT, pid, reason}, %{http_task: pid} = state) do
    new_state =
      state
      |> process_http_task_exit(reason)
      |> release_http_event_callers()
      |> reply_to_waiting_callers()

    case Timers.finalize_lifecycle(new_state) do
      {:stop, final_state} -> {:stop, :normal, final_state}
      {:continue, final_state} -> {:noreply, final_state}
    end
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(
        {:DOWN, _ref, :process, pid, reason},
        %{http_task: pid, telemetry_pending?: true} = state
      ) do
    {:noreply, store_pending_http_exit(state, reason)}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, reason}, %{http_task: pid} = state) do
    new_state =
      state
      |> process_http_task_exit(reason)
      |> release_http_event_callers()
      |> reply_to_waiting_callers()

    case Timers.finalize_lifecycle(new_state) do
      {:stop, final_state} -> {:stop, :normal, final_state}
      {:continue, final_state} -> {:noreply, final_state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case {MapSet.member?(state.consumer_refs, ref), Timers.terminal_status?(state.status)} do
      {true, true} ->
        {:noreply, %{state | consumer_refs: MapSet.delete(state.consumer_refs, ref)}}

      {true, false} ->
        new_state =
          %{state | consumer_refs: MapSet.delete(state.consumer_refs, ref)}
          |> finalize_cancelled_stream()
          |> cleanup_resources()
          |> reply_to_waiting_callers()

        {:stop, :normal, new_state}

      {false, _terminal?} ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info(
        {:completion_cleanup, token},
        %{completion_cleanup_token: token} = state
      ) do
    new_state = %{state | completion_cleanup_timer: nil, completion_cleanup_token: nil}

    case Timers.should_schedule_completion_cleanup?(new_state) do
      true -> {:stop, :normal, new_state}
      false -> {:noreply, new_state}
    end
  end

  @impl GenServer
  def handle_info({:completion_cleanup, _ref}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    cleanup_resources(state)
    :ok
  end

  ## Private Functions

  defp start_transport(%RequestPlan{transport: :finch} = plan, context, opts, stream_server_pid) do
    finch_name = Keyword.get(opts, :finch_name, ReqLLM.Finch)

    case ReqLLM.Streaming.FinchClient.start_planned_stream(
           plan,
           context,
           opts,
           stream_server_pid,
           finch_name
         ) do
      {:ok, task_pid, http_context, canonical_json} ->
        {:ok, task_pid, nil, http_context, canonical_json}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_transport(
         %RequestPlan{transport: :websocket} = plan,
         context,
         opts,
         stream_server_pid
       ) do
    case ReqLLM.Streaming.WebSocketClient.start_planned_stream(
           plan,
           context,
           opts,
           stream_server_pid
         ) do
      {:ok, task_pid, http_context, canonical_json} ->
        {:ok, task_pid, nil, http_context, canonical_json}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_transport(
         %RequestPlan{transport: :in_process} = plan,
         context,
         opts,
         stream_server_pid
       ) do
    case ReqLLM.Streaming.InProcessClient.start_stream(
           plan.provider_module,
           plan.model,
           context,
           opts,
           stream_server_pid
         ) do
      {:ok, task_pid, cancel} -> {:ok, task_pid, cancel, nil, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp object_json_mode?(%LLMDB.Model{provider: :google}, canonical_json) do
    get_in(canonical_json, ["generationConfig", "responseMimeType"]) == "application/json"
  end

  defp object_json_mode?(_model, _canonical_json), do: false

  defp validate_high_watermark!(high_watermark)
       when is_integer(high_watermark) and high_watermark > 0,
       do: high_watermark

  defp validate_high_watermark!(high_watermark) do
    raise ArgumentError,
          ":high_watermark must be a positive integer, got: #{inspect(high_watermark)}"
  end

  defp apply_http_event(event, %{telemetry_pending?: true} = state) do
    {:ok, %{state | pending_http_events: state.pending_http_events ++ [event]}}
  end

  defp apply_http_event(event, state) do
    {:reply, reply, new_state} = process_http_event(event, state)
    {reply, new_state}
  end

  defp finish_http_event_call(event, from, reply, state) do
    if backpressure_required?(event, state) do
      {:noreply, %{state | blocked_http_event: {from, reply}}}
    else
      reply_with_lifecycle(reply, state)
    end
  end

  defp reply_with_lifecycle(reply, state) do
    case Timers.finalize_lifecycle(state) do
      {:stop, final_state} -> {:stop, :normal, reply, final_state}
      {:continue, final_state} -> {:reply, reply, final_state}
    end
  end

  defp backpressure_required?({:data, _chunk}, state) do
    active_stream?(state) and backpressure_saturated?(state)
  end

  defp backpressure_required?({:canonical_chunk, _chunk}, state) do
    active_stream?(state) and backpressure_saturated?(state)
  end

  defp backpressure_required?(_event, _state), do: false

  defp active_stream?(%{status: :done}), do: false
  defp active_stream?(%{status: {:error, _reason}}), do: false
  defp active_stream?(_state), do: true

  defp backpressure_saturated?(%{telemetry_pending?: true}), do: true

  defp backpressure_saturated?(state) do
    :queue.len(state.queue) >= state.high_watermark
  end

  defp resume_http_event_callers(%{blocked_http_event: nil} = state) do
    drain_pending_http_calls(state)
  end

  defp resume_http_event_callers(state) do
    if active_stream?(state) and backpressure_saturated?(state) do
      state
    else
      {from, reply} = state.blocked_http_event
      GenServer.reply(from, reply)

      state
      |> Map.put(:blocked_http_event, nil)
      |> drain_pending_http_calls()
    end
  end

  defp drain_pending_http_calls(%{blocked_http_event: nil} = state) do
    case :queue.out(state.pending_http_calls) do
      {{:value, {from, event}}, pending_http_calls} ->
        {reply, new_state} =
          apply_http_event(event, %{state | pending_http_calls: pending_http_calls})

        cond do
          not active_stream?(new_state) ->
            GenServer.reply(from, reply)
            release_http_event_callers(new_state)

          backpressure_required?(event, new_state) ->
            %{new_state | blocked_http_event: {from, reply}}

          true ->
            GenServer.reply(from, reply)
            drain_pending_http_calls(new_state)
        end

      {:empty, _pending_http_calls} ->
        state
    end
  end

  defp drain_pending_http_calls(state), do: state

  defp release_http_event_callers(state) do
    case state.blocked_http_event do
      nil -> :ok
      {from, reply} -> GenServer.reply(from, reply)
    end

    state.pending_http_calls
    |> :queue.to_list()
    |> Enum.each(fn {from, _event} -> GenServer.reply(from, :ok) end)

    %{state | blocked_http_event: nil, pending_http_calls: :queue.new()}
  end

  defp process_http_event(_event, %{status: {:error, _reason}} = state) do
    {:reply, :ok, state}
  end

  defp process_http_event(
         {:transport_fallback, :http, _reason, http_context, canonical_json},
         state
       ) do
    new_state = %{
      state
      | decoder: Decoder.reset_http(state.decoder),
        http_context: http_context,
        canonical_json: canonical_json,
        http_status: nil,
        headers: []
    }

    {:reply, :ok, new_state}
  end

  defp process_http_event({:status, status}, state) do
    new_state = %{state | http_status: status}
    {:reply, :ok, new_state}
  end

  defp process_http_event({:headers, headers}, state) do
    alias ReqLLM.Streaming.Fixtures.HTTPContext

    updated_http_context =
      if state.http_context do
        status = state.http_status || 200
        HTTPContext.update_response(state.http_context, status, Map.new(headers))
      else
        state.http_context
      end

    new_state = %{state | headers: headers, http_context: updated_http_context}
    {:reply, :ok, new_state}
  end

  defp process_http_event({:data, chunk}, state) do
    if state.http_status && state.http_status >= 400 do
      error = build_http_error(state.http_status, chunk, state.headers)

      new_state =
        state
        |> finalize_failed_stream(error)
        |> reply_to_waiting_callers()

      {:reply, :ok, new_state}
    else
      process_data_chunk(chunk, state)
    end
  end

  defp process_http_event({:canonical_chunk, %StreamChunk{} = chunk}, state) do
    chunks = [chunk]

    new_state =
      state
      |> then(&Chunks.enqueue_chunks(chunks, &1))
      |> Timers.reset_metadata_waiter_timeouts(chunks)
      |> Timers.reset_stream_idle_timeout(chunks)

    new_state =
      if Decoder.terminal_chunk?(chunk) do
        finalize_stream_with_fixture(%{new_state | terminated?: true})
      else
        new_state
      end

    {:reply, :ok, reply_to_waiting_callers(new_state)}
  end

  defp process_http_event({:canonical_chunk, value}, state) do
    reason = {:invalid_in_process_stream_item, value}

    new_state =
      state
      |> finalize_failed_stream(reason)
      |> reply_to_waiting_callers()

    {:reply, :ok, new_state}
  end

  defp process_http_event(:done, %{http_status: status} = state)
       when is_integer(status) and status >= 400 do
    error = build_http_error(status, nil, state.headers)

    new_state =
      state
      |> finalize_failed_stream(error)
      |> reply_to_waiting_callers()

    {:reply, :ok, new_state}
  end

  defp process_http_event(:done, state) do
    new_state = finalize_stream_with_fixture(state) |> reply_to_waiting_callers()
    {:reply, :ok, new_state}
  end

  defp process_http_event({:error, reason}, state) do
    new_state =
      state
      |> finalize_failed_stream(reason)
      |> reply_to_waiting_callers()

    {:reply, :ok, new_state}
  end

  defp process_http_event({:cancelled, _reason}, state) do
    new_state = state |> finalize_cancelled_stream() |> reply_to_waiting_callers()
    {:reply, :ok, new_state}
  end

  defp drain_pending_http_events(%{pending_http_events: []} = state) do
    state
    |> Map.put(:telemetry_pending?, false)
    |> drain_pending_http_exit()
  end

  defp drain_pending_http_events(state) do
    pending_events = state.pending_http_events
    state = %{state | telemetry_pending?: false, pending_http_events: []}

    Enum.reduce(pending_events, state, fn event, acc ->
      {:reply, _reply, new_acc} = process_http_event(event, acc)
      new_acc
    end)
    |> drain_pending_http_exit()
  end

  defp drain_pending_http_exit(%{pending_http_exit: nil} = state), do: state

  defp drain_pending_http_exit(state) do
    state
    |> Map.put(:pending_http_exit, nil)
    |> process_http_task_exit(state.pending_http_exit)
    |> reply_to_waiting_callers()
  end

  defp store_pending_http_exit(%{pending_http_exit: nil} = state, reason) do
    %{state | pending_http_exit: reason}
  end

  defp store_pending_http_exit(state, _reason), do: state

  defp process_http_task_exit(%{status: :done} = state, _reason), do: state
  defp process_http_task_exit(%{status: {:error, _reason}} = state, _exit_reason), do: state

  defp process_http_task_exit(state, reason) when reason in [:normal, :shutdown] do
    finalize_stream_with_fixture(state)
  end

  defp process_http_task_exit(state, {:shutdown, _}) do
    finalize_stream_with_fixture(state)
  end

  defp process_http_task_exit(state, reason) do
    finalize_failed_stream(state, {:http_task_failed, reason})
  end

  # A terminal usage event can precede the final HTTP chunks. Save recordings at HTTP completion.
  defp process_data_chunk(chunk, state) do
    state =
      if state.fixture_path && is_binary(chunk) do
        new_bytes = state.raw_bytes + byte_size(chunk)

        if new_bytes > 100_000_000 and state.raw_bytes <= 100_000_000 do
          Logger.warning(
            "Streaming fixture exceeded 100MB at #{state.fixture_path} - consider reviewing test data size"
          )
        end

        %{state | raw_iodata: [chunk | state.raw_iodata], raw_bytes: new_bytes}
      else
        state
      end

    {stream_chunks, terminated?, decoder} =
      case Decoder.decode(chunk, state.decoder) do
        {:ok, chunks, terminated?, decoder} ->
          {chunks, terminated?, decoder}

        {:error, reason, decoder} ->
          Logger.warning("Protocol parse error: #{inspect(reason)}")
          {[], false, decoder}
      end

    new_state =
      Chunks.enqueue_chunks(stream_chunks, %{state | decoder: decoder})
      |> Timers.reset_metadata_waiter_timeouts(stream_chunks)
      |> Timers.reset_stream_idle_timeout(stream_chunks)

    new_state =
      cond do
        not terminated? -> new_state
        state.fixture_path != nil -> %{new_state | terminated?: true}
        true -> finalize_stream_with_fixture(%{new_state | terminated?: true})
      end

    new_state = reply_to_waiting_callers(new_state)
    {:reply, :ok, new_state}
  end

  defp dequeue_chunk(state) do
    case :queue.out(state.queue) do
      {{:value, chunk}, new_queue} ->
        new_state = %{state | queue: new_queue}
        {:ok, chunk, new_state}

      {:empty, _} ->
        {:empty, state}
    end
  end

  defp finalize_stream(state) do
    state = flush_stream_state(state)

    extra_flush_chunks =
      if state.object_json_mode? do
        full = state.object_acc |> IO.iodata_to_binary() |> String.trim()

        Debug.dbug(fn -> "JSON mode finalize: accumulated=#{inspect(full)}" end,
          component: :stream_server
        )

        case Jason.decode(full) do
          {:ok, obj} ->
            Debug.dbug(fn -> "Parsed object: #{inspect(obj)}" end, component: :stream_server)

            [ReqLLM.StreamChunk.tool_call("structured_output", obj)]

          {:error, reason} ->
            Debug.dbug(fn -> "Failed to parse JSON: #{inspect(reason)}" end,
              component: :stream_server
            )

            []
        end
      else
        []
      end

    state =
      state
      |> then(&Chunks.enqueue_chunks(extra_flush_chunks, &1))

    metadata = Metadata.extract_final_metadata(state)

    state
    |> Map.put(:status, :done)
    |> Map.put(:metadata, metadata)
    |> Metadata.maybe_emit_stream_stop(metadata[:finish_reason] || :unknown)
    |> Timers.cancel_timeout_budgets()
  end

  defp finalize_cancelled_stream(%{status: :done} = state), do: state
  defp finalize_cancelled_stream(%{status: {:error, _reason}} = state), do: state

  defp finalize_cancelled_stream(state) do
    state = flush_stream_state(state)

    metadata =
      state
      |> Metadata.extract_final_metadata()
      |> Map.put(:finish_reason, :cancelled)

    state
    |> Map.put(:status, :done)
    |> Map.put(:queue, :queue.new())
    |> Map.put(:metadata, metadata)
    |> Metadata.maybe_emit_stream_stop(:cancelled)
    |> Timers.cancel_timeout_budgets()
  end

  defp flush_stream_state(%{canonical_stream?: true} = state), do: state

  defp flush_stream_state(state) do
    {protocol_chunks, terminated?, decoder} = Decoder.flush_protocol(state.decoder)

    state =
      Chunks.enqueue_chunks(protocol_chunks, %{
        state
        | decoder: decoder,
          terminated?: state.terminated? or terminated?
      })

    {provider_chunks, decoder} = Decoder.flush_provider(state.decoder)
    Chunks.enqueue_chunks(provider_chunks, %{state | decoder: decoder})
  end

  defp finalize_stream_with_fixture(state) do
    Debug.dbug(
      fn ->
        "finalize_stream_with_fixture: fixture_path=#{inspect(state.fixture_path)}, has_http_context=#{inspect(state.http_context != nil)}, has_canonical_json=#{inspect(state.canonical_json != nil)}, already_saved=#{state.fixture_saved?}"
      end,
      component: :stream_server
    )

    # Only save once - guard against multiple finalization calls
    if state.fixture_path && state.http_context && state.canonical_json && !state.fixture_saved? do
      Debug.dbug(
        fn ->
          "Attempting to save streaming fixture to #{Path.relative_to_cwd(state.fixture_path)}"
        end,
        component: :stream_server
      )

      try do
        fixture_backend = state.fixture_backend

        case Code.ensure_loaded(fixture_backend) do
          {:module, ^fixture_backend} ->
            Debug.dbug(
              fn -> "Calling save_streaming_fixture with #{state.raw_bytes} bytes..." end,
              component: :stream_server
            )

            iodata = Enum.reverse(state.raw_iodata)

            fixture_backend.save_streaming_fixture(
              state.http_context,
              state.fixture_path,
              state.canonical_json,
              state.model,
              iodata
            )

            Debug.dbug("save_streaming_fixture completed", component: :stream_server)

          {:error, _} ->
            Debug.dbug("Could not load ReqLLM.Step.Fixture.Backend", component: :stream_server)
            :ok
        end
      rescue
        error ->
          Debug.dbug(fn -> "Error saving fixture: #{inspect(error)}" end,
            component: :stream_server
          )

          Logger.warning("Failed to save streaming fixture: #{inspect(error)}")
          reraise error, __STACKTRACE__
      end

      # Mark as saved to prevent duplicate saves
      state = %{state | fixture_saved?: true}
      Debug.dbug("Fixture marked as saved", component: :stream_server)
      # Continue with normal finalization
      finalize_stream(state)
    else
      Debug.dbug("Skipping fixture save - missing requirements or already saved",
        component: :stream_server
      )

      # Continue with normal finalization
      finalize_stream(state)
    end
  end

  defp finalize_failed_stream(state, reason) do
    metadata = Metadata.error_metadata(state, reason)

    state
    |> Map.put(:status, {:error, reason})
    |> Map.put(:metadata, metadata)
    |> Metadata.maybe_emit_stream_exception(reason)
    |> Timers.cancel_timeout_budgets()
  end

  defp reply_with_metadata(state) do
    new_state = %{state | metadata_delivered?: true}

    case Timers.finalize_lifecycle(new_state) do
      {:stop, final_state} -> {:stop, :normal, {:ok, final_state.metadata}, final_state}
      {:continue, final_state} -> {:reply, {:ok, final_state.metadata}, final_state}
    end
  end

  defp reply_to_waiting_callers(state) do
    {replied_callers, remaining_callers} =
      Enum.split_with(state.waiting_callers, fn caller ->
        can_reply_to_caller?(caller, state)
      end)

    # Thread the state through each reply to preserve queue updates
    updated_state =
      Enum.reduce(replied_callers, state, fn caller, acc_state ->
        reply_to_caller(caller, acc_state)
      end)

    %{updated_state | waiting_callers: remaining_callers}
  end

  defp can_reply_to_caller?(%{type: :next}, state) do
    not :queue.is_empty(state.queue) or state.status == :done or match?({:error, _}, state.status)
  end

  defp can_reply_to_caller?(%{type: :metadata}, state) do
    state.status == :done or match?({:error, _}, state.status)
  end

  defp reply_to_caller(%{from: from, type: :next} = caller, state) do
    Timers.cancel_waiting_caller_timer(caller)

    case {dequeue_chunk(state), state.status} do
      {{:ok, chunk, new_state}, _} ->
        GenServer.reply(from, {:ok, chunk})
        new_state

      {{:empty, _}, :done} ->
        GenServer.reply(from, :halt)
        %{state | terminal_delivered?: true}

      {{:empty, _}, {:error, reason}} ->
        GenServer.reply(from, {:error, reason})
        %{state | terminal_delivered?: true}

      {{:empty, _}, _} ->
        GenServer.reply(from, {:error, :unexpected_empty_queue})
        state
    end
  end

  defp reply_to_caller(%{from: from, type: :metadata} = caller, %{status: :done} = state) do
    Timers.cancel_waiting_caller_timer(caller)
    GenServer.reply(from, {:ok, state.metadata})
    %{state | metadata_delivered?: true}
  end

  defp reply_to_caller(
         %{from: from, type: :metadata} = caller,
         %{status: {:error, _reason}} = state
       ) do
    Timers.cancel_waiting_caller_timer(caller)
    GenServer.reply(from, {:ok, state.metadata})
    %{state | metadata_delivered?: true}
  end

  defp reply_to_caller(%{from: from, type: :metadata} = caller, state) do
    Timers.cancel_waiting_caller_timer(caller)
    GenServer.reply(from, {:error, :not_ready})
    state
  end

  defp register_waiting_caller(state, from, type, timeout) do
    token = make_ref()
    timer = Timers.start_waiting_caller_timer(token, timeout)

    caller = %{from: from, type: type, token: token, timer: timer, timeout: timeout}
    %{state | waiting_callers: state.waiting_callers ++ [caller]}
  end

  defp pop_waiting_caller(state, token) do
    {matched, remaining} =
      Enum.split_with(state.waiting_callers, fn caller -> caller.token == token end)

    {List.first(matched), %{state | waiting_callers: remaining}}
  end

  defp cleanup_resources(state) do
    {transport_cancel, state} =
      state
      |> release_http_event_callers()
      |> Timers.cancel_timeout_budgets()
      |> pop_transport_cancel()

    # Kill HTTP task if running
    if state.http_task && Process.alive?(state.http_task) do
      Process.exit(state.http_task, :cancelled)
    end

    ReqLLM.Streaming.InProcessClient.cancel_stream(transport_cancel)
    Timers.cancel_completion_cleanup(state)
  end

  defp pop_transport_cancel(%{transport_cancel: nil} = state), do: {nil, state}

  defp pop_transport_cancel(%{transport_cancel: cancel} = state) do
    callback = if transport_cancel_required?(state), do: cancel
    {callback, %{state | transport_cancel: nil}}
  end

  defp transport_cancel_required?(%{status: :done, metadata: metadata}) do
    Map.get(metadata, :finish_reason) == :cancelled
  end

  defp transport_cancel_required?(_state), do: true

  defp handle_timeout_budget(state, kind, timeout) do
    error = ReqLLM.TimeoutBudget.error(kind, timeout)

    new_state =
      state
      |> finalize_failed_stream(error)
      |> reply_to_waiting_callers()
      |> cleanup_resources()

    case Timers.finalize_lifecycle(new_state) do
      {:stop, final_state} -> {:stop, :normal, final_state}
      {:continue, final_state} -> {:noreply, final_state}
    end
  end

  defp drain_pending_retry_events(state) do
    state.pending_retry_events
    |> Enum.reverse()
    |> Enum.each(&ReqLLM.Telemetry.retry_request(state.telemetry, &1))

    %{state | pending_retry_events: []}
  end

  defp build_http_error(status, chunk, headers) do
    Failure.api_error(status, chunk, headers)
  end

  defp normalize_in_process_event({:chunk, chunk}), do: {:canonical_chunk, chunk}
  defp normalize_in_process_event({:error, reason}), do: {:error, reason}
  defp normalize_in_process_event(:done), do: :done
end

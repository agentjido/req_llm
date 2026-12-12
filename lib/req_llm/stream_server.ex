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
  while the producer is suspended.
  """

  use GenServer

  alias ReqLLM.FixtureCapture
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.RequestPlan
  alias ReqLLM.StreamChunk
  alias ReqLLM.Streaming.Decoder
  alias ReqLLM.Streaming.Failure
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.StreamServer.Message
  alias ReqLLM.StreamServer.Processor
  alias ReqLLM.Telemetry.StreamHooks
  alias ReqLLM.Usage.StreamMerge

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
    message_acc: %ReqLLM.Provider.ChunkAccumulator{},
    builtin_tool_timing: %{}
  ]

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
      fixture_path: Keyword.get(opts, :fixture_path),
      fixture_backend: Keyword.get(opts, :fixture_backend, ReqLLM.FixtureCapture),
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
  @spec next(server(), timeout()) :: {:ok, StreamChunk.t()} | :halt | {:error, any()}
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
  @spec start_stream(
          server(),
          RequestPlan.t(),
          ReqLLM.Context.t(),
          (any(), any() -> map() | nil) | nil
        ) :: {:ok, pid(), any(), any()} | {:error, term()}
  def start_stream(server, plan, context, telemetry_fun \\ nil)

  def start_stream(server, %RequestPlan{} = plan, %ReqLLM.Context{} = context, nil) do
    GenServer.call(server, {:start_stream, plan, context, :immediate}, :infinity)
  end

  def start_stream(server, %RequestPlan{} = plan, %ReqLLM.Context{} = context, telemetry_fun)
      when is_function(telemetry_fun, 2) do
    case GenServer.call(server, {:start_stream, plan, context, :await_telemetry}, :infinity) do
      {:ok, server_pid, task_pid, http_context, canonical_json, ack_ref} ->
        install_stream_telemetry(
          server_pid,
          ack_ref,
          task_pid,
          http_context,
          canonical_json,
          telemetry_fun
        )

      {:error, reason} ->
        {:error, reason}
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
    {:reply, reply, new_state} = process_http_event(event, state)
    finish_http_event_call(event, from, reply, new_state)
  end

  @impl GenServer
  def handle_call({:http_event, event}, from, state) do
    pending_http_calls = :queue.in({from, event}, state.pending_http_calls)
    {:noreply, %{state | pending_http_calls: pending_http_calls}}
  end

  @impl GenServer
  def handle_call({:next, timeout}, from, state) do
    state = cancel_completion_cleanup(%{state | stream_requested?: true})

    case dequeue_chunk(state) do
      {:ok, chunk, new_state} ->
        reply_with_lifecycle({:ok, chunk}, resume_http_event_callers(new_state))

      {:empty, new_state} ->
        case state.status do
          :done ->
            reply_with_lifecycle(:halt, %{new_state | terminal_delivered?: true})

          {:error, reason} ->
            reply_with_lifecycle({:error, reason}, %{new_state | terminal_delivered?: true})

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
  def handle_call({:start_stream, plan, context, mode}, {caller_pid, _} = from, state) do
    case start_transport_session(plan, context, state) do
      {:ok, task_pid, http_context, canonical_json, new_state} ->
        if mode == :await_telemetry do
          await_caller_telemetry(
            from,
            caller_pid,
            task_pid,
            http_context,
            canonical_json,
            new_state
          )
        else
          {:reply, {:ok, task_pid, http_context, canonical_json},
           start_timeout_budgets(new_state)}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_call({:attach_http_task, task_pid}, _from, state) do
    Process.monitor(task_pid)
    {:reply, :ok, %{state | http_task: task_pid, status: :streaming}}
  end

  @impl GenServer
  def handle_call({:set_fixture_context, http_context, canonical_json}, _from, state) do
    new_state = %{
      state
      | http_context: http_context,
        canonical_json: canonical_json,
        object_json_mode?: Processor.object_json_mode?(state.model.provider, canonical_json),
        object_acc: []
    }

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:set_telemetry_context, telemetry_context}, _from, state) do
    new_state =
      state
      |> Map.put(:telemetry, telemetry_context)
      |> start_timeout_budgets()

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:await_metadata, timeout}, from, state) do
    if terminal_status?(state.status) do
      reply_with_lifecycle({:ok, state.metadata}, %{state | metadata_delivered?: true})
    else
      {:noreply, register_waiting_caller(state, from, :metadata, timeout)}
    end
  end

  @impl GenServer
  def handle_cast({:retry_event, retry}, state) do
    StreamHooks.retry_event(state.telemetry, [], retry)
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
  def handle_info({:EXIT, pid, reason}, %{http_task: pid} = state) do
    handle_http_task_exit(state, reason)
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, reason}, %{http_task: pid} = state) do
    handle_http_task_exit(state, reason)
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case {MapSet.member?(state.consumer_refs, ref), terminal_status?(state.status)} do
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

    case should_schedule_completion_cleanup?(new_state) do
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

  defp install_stream_telemetry(
         server_pid,
         ack_ref,
         task_pid,
         http_context,
         canonical_json,
         telemetry_fun
       ) do
    telemetry_context = telemetry_fun.(http_context, canonical_json)
    send(server_pid, {:telemetry_ready, ack_ref, telemetry_context})
    {:ok, task_pid, http_context, canonical_json}
  rescue
    error ->
      send(server_pid, {:telemetry_abort, ack_ref})
      reraise error, __STACKTRACE__
  catch
    kind, reason ->
      send(server_pid, {:telemetry_abort, ack_ref})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp await_caller_telemetry(from, caller_pid, task_pid, http_context, canonical_json, state) do
    caller_ref = Process.monitor(caller_pid)
    ack_ref = make_ref()
    GenServer.reply(from, {:ok, self(), task_pid, http_context, canonical_json, ack_ref})

    receive do
      {:telemetry_ready, ^ack_ref, telemetry_context} ->
        Process.demonitor(caller_ref, [:flush])
        ready_state = state |> Map.put(:telemetry, telemetry_context) |> start_timeout_budgets()
        {:noreply, ready_state}

      {:telemetry_abort, ^ack_ref} ->
        Process.demonitor(caller_ref, [:flush])
        {:stop, :normal, cleanup_resources(state)}

      {:DOWN, ^caller_ref, :process, ^caller_pid, _reason} ->
        {:stop, :normal, cleanup_resources(state)}
    end
  end

  defp start_transport_session(plan, context, state) do
    streamer_opts = Keyword.delete(plan.options, :defer_http_events_until_telemetry?)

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
            object_json_mode?: Processor.object_json_mode?(plan.model.provider, canonical_json),
            object_acc: []
        }

        {:ok, task_pid, http_context, canonical_json, new_state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_transport(%RequestPlan{} = plan, context, opts, stream_server_pid) do
    start_transport(
      Adapter.execution_transport(plan),
      Adapter.execution_provider_module(plan),
      plan,
      context,
      opts,
      stream_server_pid
    )
  end

  defp start_transport(transport, provider_module, plan, context, opts, stream_server_pid)
       when transport in [:finch, :websocket] do
    finch_name = Keyword.get(opts, :finch_name, ReqLLM.Finch)
    client = stream_client(transport)

    case client.start_stream(
           provider_module,
           plan.model,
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

  defp start_transport(:in_process, provider_module, plan, context, opts, stream_server_pid) do
    case ReqLLM.Streaming.InProcessClient.start_stream(
           provider_module,
           plan.model,
           context,
           opts,
           stream_server_pid
         ) do
      {:ok, task_pid, cancel} -> {:ok, task_pid, cancel, nil, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stream_client(:finch), do: ReqLLM.Streaming.FinchClient
  defp stream_client(:websocket), do: ReqLLM.Streaming.WebSocketClient

  defp validate_high_watermark!(high_watermark)
       when is_integer(high_watermark) and high_watermark > 0,
       do: high_watermark

  defp validate_high_watermark!(high_watermark) do
    raise ArgumentError,
          ":high_watermark must be a positive integer, got: #{inspect(high_watermark)}"
  end

  defp finish_http_event_call(event, from, reply, state) do
    if backpressure_required?(event, state) do
      {:noreply, %{state | blocked_http_event: {from, reply}}}
    else
      reply_with_lifecycle(reply, state)
    end
  end

  defp reply_with_lifecycle(reply, state) do
    case finalize_lifecycle(state) do
      {:stop, final_state} -> {:stop, :normal, reply, final_state}
      {:continue, final_state} -> {:reply, reply, final_state}
    end
  end

  defp noreply_with_lifecycle(state) do
    case finalize_lifecycle(state) do
      {:stop, final_state} -> {:stop, :normal, final_state}
      {:continue, final_state} -> {:noreply, final_state}
    end
  end

  defp backpressure_required?({kind, _chunk}, state) when kind in [:data, :canonical_chunk] do
    active_stream?(state) and backpressure_saturated?(state)
  end

  defp backpressure_required?(_event, _state), do: false

  defp active_stream?(%{status: status}), do: not terminal_status?(status)

  defp backpressure_saturated?(state), do: :queue.len(state.queue) >= state.high_watermark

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
        {:reply, reply, new_state} =
          process_http_event(event, %{state | pending_http_calls: pending_http_calls})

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
    {:reply, :ok, %{state | http_status: status}}
  end

  defp process_http_event({:headers, headers}, state) do
    updated_http_context =
      if state.http_context do
        status = state.http_status || 200
        HTTPContext.update_response(state.http_context, status, Map.new(headers))
      else
        state.http_context
      end

    {:reply, :ok, %{state | headers: headers, http_context: updated_http_context}}
  end

  defp process_http_event({:data, chunk}, %{http_status: status} = state)
       when is_integer(status) and status >= 400 do
    fail_http_event(state, Failure.api_error(status, chunk, state.headers))
  end

  defp process_http_event({:data, chunk}, state) do
    process_data_chunk(chunk, state)
  end

  defp process_http_event({:canonical_chunk, %StreamChunk{} = chunk}, state) do
    chunks = [chunk]

    new_state =
      state
      |> then(&enqueue_chunks(chunks, &1))
      |> reset_metadata_waiter_timeouts(chunks)
      |> reset_stream_idle_timeout(chunks)
      |> maybe_finalize_terminated(Decoder.terminal_chunk?(chunk))
      |> reply_to_waiting_callers()

    {:reply, :ok, new_state}
  end

  defp process_http_event({:canonical_chunk, value}, state) do
    fail_http_event(state, {:invalid_in_process_stream_item, value})
  end

  defp process_http_event(:done, %{http_status: status} = state)
       when is_integer(status) and status >= 400 do
    fail_http_event(state, Failure.api_error(status, nil, state.headers))
  end

  defp process_http_event(:done, state) do
    {:reply, :ok, state |> finalize_stream_with_fixture() |> reply_to_waiting_callers()}
  end

  defp process_http_event({:error, reason}, state) do
    fail_http_event(state, reason)
  end

  defp process_http_event({:cancelled, _reason}, state) do
    {:reply, :ok, state |> finalize_cancelled_stream() |> reply_to_waiting_callers()}
  end

  defp fail_http_event(state, reason) do
    {:reply, :ok, state |> finalize_failed_stream(reason) |> reply_to_waiting_callers()}
  end

  defp maybe_finalize_terminated(state, true),
    do: finalize_stream_with_fixture(%{state | terminated?: true})

  defp maybe_finalize_terminated(state, false), do: state

  defp handle_http_task_exit(state, reason) do
    %{state | http_task: nil}
    |> process_http_task_exit(reason)
    |> release_http_event_callers()
    |> reply_to_waiting_callers()
    |> noreply_with_lifecycle()
  end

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

  defp process_data_chunk(chunk, state) do
    {raw_iodata, raw_bytes} =
      FixtureCapture.capture_chunk(state.fixture_path, state.raw_iodata, state.raw_bytes, chunk)

    state = %{state | raw_iodata: raw_iodata, raw_bytes: raw_bytes}
    {stream_chunks, terminated?, decoder} = Processor.decode(chunk, state.decoder)

    new_state =
      enqueue_chunks(stream_chunks, %{state | decoder: decoder})
      |> reset_metadata_waiter_timeouts(stream_chunks)
      |> reset_stream_idle_timeout(stream_chunks)
      |> maybe_finalize_terminated(terminated?)
      |> reply_to_waiting_callers()

    {:reply, :ok, new_state}
  end

  defp enqueue_chunks(chunks, state) do
    pricing = Map.take(state, [:model, :pricing_context, :http_context, :canonical_json])

    {new_queue, updated_metadata, new_obj_acc, telemetry, message_acc, builtin_timing} =
      Enum.reduce(
        chunks,
        {state.queue, state.metadata, state.object_acc, state.telemetry, state.message_acc,
         state.builtin_tool_timing},
        fn chunk, {queue, metadata, obj_acc, telemetry, msg_acc, timing} ->
          {public_chunk, timing} = Processor.project_chunk(chunk, timing)

          new_queue =
            case public_chunk do
              nil -> queue
              chunk -> :queue.in(chunk, queue)
            end

          updated_metadata = StreamMerge.merge_chunk(metadata, chunk, pricing)
          obj_acc = Processor.push_object_json(obj_acc, state.object_json_mode?, public_chunk)
          msg_acc = Message.push(msg_acc, public_chunk)
          telemetry = ReqLLM.Telemetry.observe_public_chunk(telemetry, public_chunk)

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

  defp dequeue_chunk(state) do
    case :queue.out(state.queue) do
      {{:value, chunk}, new_queue} -> {:ok, chunk, %{state | queue: new_queue}}
      {:empty, _} -> {:empty, state}
    end
  end

  defp finalize_stream(state) do
    state = flush_stream_state(state)

    extra_flush_chunks =
      Processor.final_object_chunks(state.object_json_mode?, state.object_acc)

    state = enqueue_chunks(extra_flush_chunks, state)
    metadata = extract_final_metadata(state)

    state
    |> Map.put(:status, :done)
    |> Map.put(:metadata, metadata)
    |> maybe_emit_stream_stop(metadata[:finish_reason] || :unknown)
    |> cancel_timeout_budgets()
  end

  defp finalize_cancelled_stream(%{status: :done} = state), do: state
  defp finalize_cancelled_stream(%{status: {:error, _reason}} = state), do: state

  defp finalize_cancelled_stream(state) do
    state = flush_stream_state(state)

    metadata =
      state
      |> extract_final_metadata()
      |> Map.put(:finish_reason, :cancelled)

    state
    |> Map.put(:status, :done)
    |> Map.put(:queue, :queue.new())
    |> Map.put(:metadata, metadata)
    |> maybe_emit_stream_stop(:cancelled)
    |> cancel_timeout_budgets()
  end

  defp flush_stream_state(%{canonical_stream?: true} = state), do: state

  defp flush_stream_state(state) do
    {protocol_chunks, terminated?, decoder} = Decoder.flush_protocol(state.decoder)

    state =
      enqueue_chunks(protocol_chunks, %{
        state
        | decoder: decoder,
          terminated?: state.terminated? or terminated?
      })

    {provider_chunks, decoder} = Decoder.flush_provider(state.decoder)
    enqueue_chunks(provider_chunks, %{state | decoder: decoder})
  end

  defp finalize_stream_with_fixture(state) do
    fixture_saved? =
      state
      |> Map.take([
        :fixture_path,
        :fixture_backend,
        :http_context,
        :canonical_json,
        :model,
        :raw_iodata,
        :raw_bytes,
        :fixture_saved?
      ])
      |> FixtureCapture.save_stream()

    finalize_stream(%{state | fixture_saved?: fixture_saved?})
  end

  defp extract_final_metadata(state) do
    Processor.final_metadata(
      state.metadata,
      state.http_status,
      state.headers,
      state.telemetry,
      state.terminated?
    )
  end

  defp finalize_failed_stream(state, reason) do
    metadata =
      state
      |> extract_final_metadata()
      |> Processor.error_metadata(reason)

    state
    |> Map.put(:status, {:error, reason})
    |> Map.put(:metadata, metadata)
    |> maybe_emit_stream_exception(reason)
    |> cancel_timeout_budgets()
  end

  defp reply_to_waiting_callers(state) do
    {replied_callers, remaining_callers} =
      Enum.split_with(state.waiting_callers, &can_reply_to_caller?(&1, state))

    updated_state = Enum.reduce(replied_callers, state, &reply_to_caller/2)
    %{updated_state | waiting_callers: remaining_callers}
  end

  defp can_reply_to_caller?(%{type: :next}, state) do
    not :queue.is_empty(state.queue) or terminal_status?(state.status)
  end

  defp can_reply_to_caller?(%{type: :metadata}, state), do: terminal_status?(state.status)

  defp reply_to_caller(%{from: from, type: :next} = caller, state) do
    cancel_waiting_caller_timer(caller)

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

  defp reply_to_caller(%{from: from, type: :metadata} = caller, state) do
    cancel_waiting_caller_timer(caller)

    if terminal_status?(state.status) do
      GenServer.reply(from, {:ok, state.metadata})
      %{state | metadata_delivered?: true}
    else
      GenServer.reply(from, {:error, :not_ready})
      state
    end
  end

  defp register_waiting_caller(state, from, type, timeout) do
    token = make_ref()
    timer = start_waiting_caller_timer(token, timeout)

    caller = %{from: from, type: type, token: token, timer: timer, timeout: timeout}
    %{state | waiting_callers: state.waiting_callers ++ [caller]}
  end

  defp reset_metadata_waiter_timeouts(state, chunks) do
    if Enum.any?(chunks, &semantic_progress_chunk?/1) do
      waiting_callers = Enum.map(state.waiting_callers, &reset_metadata_waiter_timeout/1)
      %{state | waiting_callers: waiting_callers}
    else
      state
    end
  end

  defp semantic_progress_chunk?(%StreamChunk{type: type})
       when type in [:content, :content_part, :thinking, :tool_call],
       do: true

  defp semantic_progress_chunk?(%StreamChunk{type: :meta, metadata: metadata})
       when is_map(metadata) do
    map_size(metadata) > 0 and
      Map.get(metadata, :keepalive?) != true and Map.get(metadata, "keepalive?") != true
  end

  defp semantic_progress_chunk?(_chunk), do: false

  defp reset_metadata_waiter_timeout(%{type: :metadata, timeout: timeout} = caller)
       when is_integer(timeout) do
    cancel_waiting_caller_timer(caller)
    token = make_ref()
    %{caller | token: token, timer: start_waiting_caller_timer(token, timeout)}
  end

  defp reset_metadata_waiter_timeout(caller), do: caller

  defp start_waiting_caller_timer(_token, :infinity), do: nil

  defp start_waiting_caller_timer(token, timeout) do
    Process.send_after(self(), {:caller_timeout, token}, timeout)
  end

  defp pop_waiting_caller(state, token) do
    {matched, remaining} =
      Enum.split_with(state.waiting_callers, fn caller -> caller.token == token end)

    {List.first(matched), %{state | waiting_callers: remaining}}
  end

  defp cancel_waiting_caller_timer(%{timer: nil}), do: :ok

  defp cancel_waiting_caller_timer(%{timer: timer}) do
    Process.cancel_timer(timer, async: true, info: false)
  end

  defp cleanup_resources(state) do
    {transport_cancel, state} =
      state
      |> release_http_event_callers()
      |> cancel_timeout_budgets()
      |> pop_transport_cancel()

    if state.http_task && Process.alive?(state.http_task) do
      Process.exit(state.http_task, :cancelled)
    end

    ReqLLM.Streaming.InProcessClient.cancel_stream(transport_cancel)
    cancel_completion_cleanup(state)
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

    state
    |> finalize_failed_stream(error)
    |> reply_to_waiting_callers()
    |> cleanup_resources()
    |> noreply_with_lifecycle()
  end

  defp start_timeout_budgets(state) do
    state
    |> cancel_timeout_budgets()
    |> start_total_timeout()
    |> start_stream_idle_timeout()
  end

  defp start_total_timeout(%{total_timeout: timeout} = state) when is_integer(timeout) do
    token = make_ref()
    remaining = total_timeout_remaining(state.total_timeout_deadline, timeout)
    timer = Process.send_after(self(), {:timeout_budget, :total, token}, remaining)
    %{state | total_timeout_timer: timer, total_timeout_token: token}
  end

  defp start_total_timeout(state), do: state

  defp total_timeout_remaining(%{expires_at: _expires_at} = deadline, _timeout) do
    ReqLLM.TimeoutBudget.remaining(deadline)
  end

  defp total_timeout_remaining(_deadline, timeout), do: timeout

  defp start_stream_idle_timeout(%{stream_idle_timeout: timeout} = state)
       when is_integer(timeout) do
    token = make_ref()
    timer = Process.send_after(self(), {:timeout_budget, :stream_idle, token}, timeout)
    %{state | stream_idle_timeout_timer: timer, stream_idle_timeout_token: token}
  end

  defp start_stream_idle_timeout(state), do: state

  defp reset_stream_idle_timeout(state, chunks) do
    if Enum.any?(chunks, &semantic_progress_chunk?/1) do
      state
      |> cancel_timer(:stream_idle_timeout_timer, :stream_idle_timeout_token)
      |> start_stream_idle_timeout()
    else
      state
    end
  end

  defp cancel_timeout_budgets(state) do
    state
    |> cancel_timer(:total_timeout_timer, :total_timeout_token)
    |> cancel_timer(:stream_idle_timeout_timer, :stream_idle_timeout_token)
  end

  defp cancel_timer(state, timer_key, token_key) do
    case Map.fetch!(state, timer_key) do
      nil ->
        state

      timer ->
        Process.cancel_timer(timer, async: true, info: false)
        state |> Map.put(timer_key, nil) |> Map.put(token_key, nil)
    end
  end

  defp ready_to_stop?(state) do
    terminal_status?(state.status) and state.metadata_delivered? and state.terminal_delivered? and
      :queue.is_empty(state.queue)
  end

  defp finalize_lifecycle(state) do
    cond do
      ready_to_stop?(state) ->
        {:stop, cancel_completion_cleanup(state)}

      should_schedule_completion_cleanup?(state) ->
        {:continue, ensure_completion_cleanup_timer(state)}

      true ->
        {:continue, cancel_completion_cleanup(state)}
    end
  end

  defp should_schedule_completion_cleanup?(state) do
    terminal_status?(state.status) and state.metadata_delivered? and
      not state.stream_requested? and not state.terminal_delivered? and
      is_integer(state.completion_cleanup_after) and state.completion_cleanup_after >= 0
  end

  defp terminal_status?(:done), do: true
  defp terminal_status?({:error, _reason}), do: true
  defp terminal_status?(_status), do: false

  defp ensure_completion_cleanup_timer(%{completion_cleanup_timer: nil} = state) do
    token = make_ref()

    timer =
      Process.send_after(self(), {:completion_cleanup, token}, state.completion_cleanup_after)

    %{state | completion_cleanup_timer: timer, completion_cleanup_token: token}
  end

  defp ensure_completion_cleanup_timer(state), do: state

  defp cancel_completion_cleanup(state) do
    cancel_timer(state, :completion_cleanup_timer, :completion_cleanup_token)
  end

  defp maybe_emit_stream_stop(state, finish_reason) do
    {telemetry, metadata} =
      StreamHooks.stop(
        state.telemetry,
        state.metadata,
        state.message_acc,
        finish_reason,
        telemetry_facts(state)
      )

    %{state | telemetry: telemetry, metadata: metadata}
  end

  defp maybe_emit_stream_exception(state, reason) do
    telemetry =
      StreamHooks.exception(state.telemetry, reason, state.metadata, telemetry_facts(state))

    %{state | telemetry: telemetry}
  end

  defp telemetry_facts(state) do
    [http_status: state.http_status, builtin_tool_timing: state.builtin_tool_timing]
  end

  defp normalize_in_process_event({:chunk, chunk}), do: {:canonical_chunk, chunk}
  defp normalize_in_process_event({:error, reason}), do: {:error, reason}
  defp normalize_in_process_event(:done), do: :done
end

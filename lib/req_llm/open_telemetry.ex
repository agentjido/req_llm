defmodule ReqLLM.OpenTelemetry do
  @moduledoc """
  Bridges ReqLLM request lifecycle telemetry into OpenTelemetry GenAI client spans.

  This module listens to the existing `[:req_llm, :request, *]` events and emits a
  single client span per model call. The span follows the OpenTelemetry Generative AI
  semantic conventions where ReqLLM has normalized data available, including:

  - `gen_ai.provider.name`
  - `gen_ai.operation.name`
  - `gen_ai.request.model`
  - `gen_ai.output.type`
  - `gen_ai.response.finish_reasons`
  - `gen_ai.usage.*`
  - `error.type`

  Span export remains opt-in at the application level. You still need OpenTelemetry
  dependencies and SDK/exporter configuration in your host app. When the OpenTelemetry
  API modules are not available, `attach/2` returns `{:error, :opentelemetry_unavailable}`.

  For custom tracer integrations that want richer message and tool-call mapping
  without binding ReqLLM to a specific OpenTelemetry SDK, see
  `ReqLLM.Telemetry.OpenTelemetry`.
  """

  require Logger

  alias ReqLLM.MapAccess
  alias ReqLLM.OpenTelemetry.{Attributes, SemConv, Translator}
  alias ReqLLM.Telemetry.OpenTelemetry, as: Mapper

  @events [
    [:req_llm, :request, :start],
    [:req_llm, :request, :stop],
    [:req_llm, :request, :exception]
  ]
  @default_handler_id "req-llm-open-telemetry"
  @span_table :req_llm_open_telemetry_spans
  @default_adapter ReqLLM.OpenTelemetry.OTelAdapter

  @type content_mode :: :none | :attributes | :event

  @type attach_opt ::
          {:adapter, module()}
          | {:handler_id, term()}
          | {:content, content_mode() | boolean()}
          | {:langfuse, boolean()}
          | {atom(), term()}

  @doc """
  Returns the request lifecycle events used by the bridge.
  """
  @spec events() :: [list(atom())]
  def events, do: @events

  @doc """
  Returns whether the configured OpenTelemetry adapter is available.
  """
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) do
    adapter(opts).available?()
  end

  @doc """
  Attaches the OpenTelemetry bridge to ReqLLM request lifecycle events.

  Options:

  - `:adapter` — alternate adapter module (defaults to
    `ReqLLM.OpenTelemetry.OTelAdapter`).
  - `:content` — content capture mode. `:none` (default) emits no message
    payloads; `:attributes` promotes `gen_ai.input.messages`,
    `gen_ai.system_instructions`, `gen_ai.tool.definitions`, and
    `gen_ai.output.messages` onto the span; `:event` emits the same payload
    as a single `gen_ai.client.inference.operation.details` span event on
    the terminal lifecycle event. `true` is accepted as an alias for
    `:attributes`.
  - `:langfuse` — when `true`, adds Langfuse-specific attributes the regular
    `gen_ai.*` set doesn't cover:
      * `langfuse.observation.cost_details` — JSON-encoded `input` / `output` /
        `reasoning` / `total` breakdown, when ReqLLM has computed a cost.
      * `langfuse.observation.completion_start_time` — ISO 8601 timestamp of
        the first streamed chunk, used by Langfuse to compute time-to-first-
        token. Only set for streaming requests that produced at least one
        chunk.

  Content capture additionally requires `telemetry: [payloads: :raw]` on the
  call so the request/response payloads are available to map.

  In-flight spans are tracked in a named ETS table keyed by handler id and
  request id. If a `:start` event is observed but no `:stop`/`:exception`
  follows (e.g. the calling process crashed before emission), the entry stays
  in the table until `detach/1` runs. Long-running hosts can call
  `prune_stale_spans/2` periodically to clear out entries older than a TTL.
  """
  @spec attach(term(), keyword()) :: :ok | {:error, :already_exists | :opentelemetry_unavailable}
  def attach(handler_id \\ @default_handler_id, opts \\ []) do
    if available?(opts) do
      ensure_span_table()

      :telemetry.attach_many(
        handler_id,
        @events,
        &__MODULE__.handle_event/4,
        config(handler_id, opts)
      )
    else
      {:error, :opentelemetry_unavailable}
    end
  end

  @doc """
  Detaches the OpenTelemetry bridge and clears any in-flight spans for the handler.
  """
  @spec detach(term()) :: :ok
  def detach(handler_id \\ @default_handler_id) do
    ensure_span_table()
    :telemetry.detach(handler_id)
    delete_spans(handler_id)
    :ok
  end

  @doc """
  Removes in-flight span entries older than `ttl_ms` for `handler_id`.

  Returns the number of entries pruned. Use this from a host-side scheduler
  (e.g. an `:erlang.send_after/3` loop or a periodic GenServer tick) to
  contain the ETS table when requests start without a matching stop or
  exception event.

  A supervised storage process owns the table for the application.
  If that owner restarts, active span records and cached instruments are cleared.
  Terminal events for cleared spans are ignored. New requests start new spans.
  """
  @spec prune_stale_spans(term(), non_neg_integer()) :: non_neg_integer()
  def prune_stale_spans(handler_id \\ @default_handler_id, ttl_ms)
      when is_integer(ttl_ms) and ttl_ms >= 0 do
    ensure_span_table()
    cutoff_ms = System.monotonic_time(:millisecond) - ttl_ms

    delete_spans(handler_id, cutoff_ms)
  end

  @doc """
  Returns the GenAI span name for a ReqLLM request.
  """
  @spec span_name(map()) :: String.t()
  def span_name(metadata) do
    SemConv.span_name(
      MapAccess.get(metadata, :operation),
      Attributes.request_model(metadata) || "unknown"
    )
  end

  @doc false
  @spec handle_event(list(atom()), map(), map(), keyword()) :: :ok
  def handle_event(event, measurements, metadata, config) do
    do_handle_event(event, measurements, metadata, config)
  rescue
    error ->
      Logger.warning(fn ->
        "ReqLLM.OpenTelemetry: handler crashed on #{inspect(event)} — " <>
          Exception.format(:error, error, __STACKTRACE__)
      end)

      :ok
  end

  defp do_handle_event([:req_llm, :request, :start], _measurements, metadata, config) do
    ensure_span_table()

    if request_id = MapAccess.get(metadata, :request_id) do
      stub = Mapper.request_start(metadata, config)
      span = Translator.apply_start(stub, adapter(config), config)

      :ets.insert(
        @span_table,
        {span_key(config, request_id), span, System.monotonic_time(:millisecond)}
      )
    end

    :ok
  end

  defp do_handle_event([:req_llm, :request, :stop], measurements, metadata, config) do
    with request_id when is_binary(request_id) <- MapAccess.get(metadata, :request_id),
         {:ok, span} <- take_span(config, request_id) do
      stub = Mapper.request_stop(metadata, terminal_opts(config, measurements))
      Translator.apply_terminal(span, stub, adapter(config), config)
    end

    :ok
  end

  defp do_handle_event([:req_llm, :request, :exception], measurements, metadata, config) do
    with request_id when is_binary(request_id) <- MapAccess.get(metadata, :request_id),
         {:ok, span} <- take_span(config, request_id) do
      stub = Mapper.request_exception(metadata, terminal_opts(config, measurements))
      Translator.apply_terminal(span, stub, adapter(config), config)
    end

    :ok
  end

  defp config(handler_id, opts) do
    adapter = Keyword.get(opts, :adapter, @default_adapter)

    opts
    |> Keyword.put(:adapter, adapter)
    |> Keyword.put(:handler_id, handler_id)
    |> Keyword.put(:metrics_enabled?, metrics_enabled?(adapter))
  end

  defp adapter(opts), do: Keyword.get(opts, :adapter, @default_adapter)

  defp metrics_enabled?(adapter) do
    function_exported?(adapter, :metrics_available?, 0) and
      function_exported?(adapter, :record_histogram, 2) and
      adapter.metrics_available?()
  end

  defp terminal_opts(config, measurements) do
    Keyword.put(config, :measurements, measurements || %{})
  end

  defp ensure_span_table do
    ReqLLM.OpenTelemetry.Storage.ensure_tables()
  end

  defp span_key(config, request_id) do
    {Keyword.get(config, :handler_id, @default_handler_id), request_id}
  end

  defp take_span(config, request_id) do
    ensure_span_table()
    key = span_key(config, request_id)

    case :ets.take(@span_table, key) do
      [{^key, span, _inserted_at}] ->
        {:ok, span}

      [] ->
        :error
    end
  end

  defp delete_spans(handler_id, cutoff_ms \\ nil) do
    guards = [{:"=:=", :"$1", {:const, handler_id}}]
    guards = if is_nil(cutoff_ms), do: guards, else: guards ++ [{:"=<", :"$2", cutoff_ms}]
    :ets.select_delete(@span_table, [{{{:"$1", :_}, :_, :"$2"}, guards, [true]}])
  end
end

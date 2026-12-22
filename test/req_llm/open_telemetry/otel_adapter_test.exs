defmodule ReqLLM.OpenTelemetry.OTelAdapterTest.RecordingSdk do
  require Record

  Record.defrecord(
    :span_ctx,
    Record.extract(:span_ctx, from_lib: "opentelemetry_api/include/opentelemetry.hrl")
  )

  use GenServer

  def start_link(test_pid) do
    GenServer.start_link(__MODULE__, test_pid, name: :otel_tracer_provider_global)
  end

  @impl true
  def init(test_pid), do: {:ok, test_pid}

  @impl true
  def handle_call({:get_tracer, name, vsn, schema_url}, _from, test_pid) do
    send(test_pid, {:get_tracer, name, vsn, schema_url})
    {:reply, {__MODULE__, test_pid}, test_pid}
  end

  def start_span(_ctx, {__MODULE__, pid}, name, opts) do
    send(pid, {:start_span, name, opts})

    span_ctx(
      trace_id: 1,
      span_id: 2,
      is_valid: true,
      is_recording: true,
      span_sdk: {__MODULE__, pid}
    )
  end

  def set_attributes(span_ctx(span_sdk: {_, pid}), attributes) do
    send(pid, {:set_attributes, attributes})
    true
  end

  def add_event(span_ctx(span_sdk: {_, pid}), name, attributes) do
    send(pid, {:add_event, name, attributes})
    true
  end

  def set_status(span_ctx(span_sdk: {_, pid}), status) do
    send(pid, {:set_status, status})
    true
  end

  def end_span(span_ctx(span_sdk: {_, pid}), timestamp) do
    send(pid, {:end_span, timestamp})
    true
  end
end

defmodule ReqLLM.OpenTelemetry.OTelAdapterTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.OpenTelemetry
  alias ReqLLM.OpenTelemetry.OTelAdapter
  alias ReqLLM.OpenTelemetry.OTelAdapterTest.RecordingSdk

  @trace_id 0x0AF7651916CD43DD8448EB211C80319C
  @span_id 0x00F067AA0BA902B7
  @schema_url "https://opentelemetry.io/schemas/1.37.0"

  setup do
    :otel_ctx.clear()
    on_exit(fn -> :otel_ctx.clear() end)
    :ok
  end

  defp remote_parent, do: :otel_tracer.from_remote_span(@trace_id, @span_id, 1)

  defp install_recording_tracer do
    start_supervised!({RecordingSdk, self()})
  end

  test "is available when the OpenTelemetry tracing API is loaded" do
    assert OTelAdapter.available?()
    assert OpenTelemetry.available?()
    assert OpenTelemetry.available?(adapter: OTelAdapter)
  end

  test "reports metrics as unavailable when only the tracing API is installed" do
    refute Code.ensure_loaded?(:otel_meter)
    refute OTelAdapter.metrics_available?()
  end

  test "starts a non-recording span when no SDK and no parent span exist" do
    span = OTelAdapter.start_span("chat gpt-5", %{"gen_ai.request.model": "gpt-5"}, [])

    refute :otel_span.is_valid(span)
    refute :otel_span.is_recording(span)
  end

  test "starts client spans on the req_llm tracer with the given name and attributes" do
    install_recording_tracer()

    span = OTelAdapter.start_span("chat gpt-5", %{"gen_ai.request.model": "gpt-5"}, [])

    assert :otel_span.is_recording(span)
    vsn = to_string(Application.spec(:req_llm, :vsn))
    assert_received {:get_tracer, :req_llm, ^vsn, @schema_url}
    assert_received {:start_span, "chat gpt-5", opts}
    assert opts.kind == :client
    assert opts.attributes == %{"gen_ai.request.model": "gpt-5"}
  end

  test "starts spans inside the caller's current trace" do
    :otel_tracer.set_current_span(remote_parent())

    span = OTelAdapter.start_span("chat gpt-5", %{}, [])

    assert :otel_span.is_valid(span)
    assert :otel_span.trace_id(span) == @trace_id
  end

  test "starts child spans under the given parent rather than the current context" do
    child =
      OTelAdapter.start_child_span(
        remote_parent(),
        "execute_tool web_search",
        %{"gen_ai.tool.name": "web_search"},
        %{start_time: :opentelemetry.timestamp()},
        []
      )

    assert :otel_span.trace_id(child) == @trace_id
    assert :otel_span.span_id(child) == @span_id

    no_start_time =
      OTelAdapter.start_child_span(remote_parent(), "execute_tool file_search", %{}, %{}, [])

    assert :otel_span.trace_id(no_start_time) == @trace_id
  end

  test "span mutation callbacks forward attributes, events, statuses and end times to the span" do
    install_recording_tracer()
    span = OTelAdapter.start_span("chat gpt-5", %{}, [])

    assert :ok = OTelAdapter.set_attributes(span, %{"gen_ai.usage.input_tokens": 3}, [])
    assert_received {:set_attributes, %{"gen_ai.usage.input_tokens": 3}}

    assert :ok = OTelAdapter.add_event(span, "gen_ai.choice", %{index: 0}, [])
    assert_received {:add_event, "gen_ai.choice", %{index: 0}}

    assert :ok = OTelAdapter.set_status(span, :ok, nil, [])
    assert_received {:set_status, {:status, :ok, ""}}

    assert :ok = OTelAdapter.set_status(span, :ok, "done", [])
    assert_received {:set_status, {:status, :ok, _}}

    assert :ok = OTelAdapter.set_status(span, :error, nil, [])
    assert_received {:set_status, {:status, :error, ""}}

    assert :ok = OTelAdapter.set_status(span, :error, "boom", [])
    assert_received {:set_status, {:status, :error, "boom"}}

    assert :ok = OTelAdapter.end_span(span, [])
    assert_received {:end_span, :undefined}

    end_time = :opentelemetry.timestamp()
    assert :ok = OTelAdapter.end_span_at(span, end_time, [])
    assert_received {:end_span, ^end_time}
  end

  test "the default adapter tracks a request span from start until its terminal event" do
    handler_id = "req-llm-otel-default-#{System.unique_integer([:positive])}"
    assert :ok = OpenTelemetry.attach(handler_id)
    on_exit(fn -> OpenTelemetry.detach(handler_id) end)

    model = %LLMDB.Model{id: "gpt-5", provider: :openai}
    :otel_tracer.set_current_span(remote_parent())

    log =
      capture_log(fn ->
        for {request_id, terminal} <- [{"req-ok", :stop}, {"req-error", :exception}] do
          metadata = %{request_id: request_id, operation: :chat, provider: :openai, model: model}

          :telemetry.execute([:req_llm, :request, :start], %{system_time: 1}, metadata)
          assert OpenTelemetry.prune_stale_spans(handler_id, 60_000) == 0

          terminal_metadata =
            case terminal do
              :stop ->
                Map.merge(metadata, %{finish_reason: :stop, usage: %{input_tokens: 2}})

              :exception ->
                Map.merge(metadata, %{error: RuntimeError.exception("boom"), http_status: 500})
            end

          :telemetry.execute([:req_llm, :request, terminal], %{duration: 10}, terminal_metadata)
        end

        :telemetry.execute(
          [:req_llm, :request, :start],
          %{system_time: 1},
          %{request_id: "req-open", operation: :chat, provider: :openai, model: model}
        )
      end)

    refute log =~ "handler crashed"
    assert OpenTelemetry.prune_stale_spans(handler_id, 0) == 1
    assert OpenTelemetry.prune_stale_spans(handler_id, 0) == 0
  end
end

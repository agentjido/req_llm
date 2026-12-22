defmodule ReqLLM.OpenTelemetry.OTelAdapterTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.OpenTelemetry
  alias ReqLLM.OpenTelemetry.OTelAdapter

  @trace_id 0x0AF7651916CD43DD8448EB211C80319C
  @span_id 0x00F067AA0BA902B7

  setup do
    :otel_ctx.clear()
    on_exit(fn -> :otel_ctx.clear() end)
    :ok
  end

  defp remote_parent, do: :otel_tracer.from_remote_span(@trace_id, @span_id, 1)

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

  test "span mutation callbacks accept every status form and return :ok" do
    span = remote_parent()

    assert :ok = OTelAdapter.set_attributes(span, %{"gen_ai.usage.input_tokens": 3}, [])
    assert :ok = OTelAdapter.add_event(span, "gen_ai.choice", %{index: 0}, [])
    assert :ok = OTelAdapter.set_status(span, :ok, nil, [])
    assert :ok = OTelAdapter.set_status(span, :ok, "done", [])
    assert :ok = OTelAdapter.set_status(span, :error, nil, [])
    assert :ok = OTelAdapter.set_status(span, :error, "boom", [])
    assert :ok = OTelAdapter.end_span(span, [])
    assert :ok = OTelAdapter.end_span_at(span, :opentelemetry.timestamp(), [])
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

defmodule ReqLLM.Telemetry.RequestLifecycleTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Telemetry

  @events [
    [:req_llm, :request, :start],
    [:req_llm, :request, :stop],
    [:req_llm, :request, :exception],
    [:req_llm, :token_usage]
  ]

  @model %LLMDB.Model{provider: :openai, id: "gpt-4o"}

  def handle_event(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry_event, event, measurements, metadata})
  end

  setup do
    handler_id = "telemetry-request-lifecycle-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach_many(handler_id, @events, &__MODULE__.handle_event/4, self())
    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp started(opts \\ [], extra \\ [operation: :chat]) do
    @model
    |> Telemetry.new_context(opts, extra)
    |> Telemetry.start_request(%{})
  end

  defp stop_metadata(response) do
    context = started()
    request_id = context.request_id
    Telemetry.stop_request(context, response)

    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _measurements,
                    %{request_id: ^request_id} = metadata},
                   1_000

    metadata
  end

  test "stores and reads the request context under the public private key" do
    context = started()
    request = Telemetry.put_request_context(Req.new(), context)

    assert Telemetry.request_context(request) == context
    assert Req.Request.get_private(request, Telemetry.request_context_key()) == context
  end

  test "records the question count only for evaluation requests" do
    chat_request = Telemetry.put_request_context(Req.new(), started())
    assert Telemetry.put_evaluation_question_count(chat_request, 3) == chat_request

    evaluate_request =
      Telemetry.put_request_context(Req.new(), started([], operation: :evaluate))

    updated = Telemetry.put_evaluation_question_count(evaluate_request, 3)
    assert Telemetry.request_context(updated).request_summary.question_count == 3
  end

  test "reads the payload mode from string-keyed telemetry options" do
    context = Telemetry.new_context(@model, text: "hello", telemetry: %{"payloads" => "raw"})
    assert context.payload_mode == :raw

    for telemetry <- [:raw, "raw", %{"payloads" => "everything"}] do
      assert Telemetry.new_context(@model, text: "hello", telemetry: telemetry).payload_mode ==
               :none
    end
  end

  test "an explicit reasoning contract option overrides the provider's own contract" do
    model = %{@model | capabilities: %{reasoning: %{enabled: true}}}

    reasoning =
      model
      |> Telemetry.new_context([telemetry_reasoning_contract: :anthropic_thinking],
        operation: :chat
      )
      |> Telemetry.start_request(%{"thinking" => %{"type" => "enabled", "budget_tokens" => 2048}})
      |> Telemetry.reasoning_metadata()
      |> Map.fetch!(:reasoning)

    assert reasoning.effective_mode == :enabled
    assert reasoning.effective_budget_tokens == 2048
  end

  test "ignores an exception reported after the request already stopped" do
    context = started()
    request_id = context.request_id
    stopped = Telemetry.stop_request(context, %{status: 200})

    assert Telemetry.exception_request(stopped, RuntimeError.exception("late")) == stopped
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, %{request_id: ^request_id}}
    refute_received {:telemetry_event, [:req_llm, :request, :exception], _, _}
  end

  test "reads the HTTP status and finish reason from plain response maps" do
    metadata = stop_metadata(%{status: 201, finish_reason: "content_filter"})

    assert metadata.http_status == 201
    assert metadata.finish_reason == :content_filter
  end

  test "normalizes provider finish reason strings on stop" do
    expected = %{
      "tool_calls" => :tool_calls,
      "content_filter" => :content_filter,
      "cancelled" => :cancelled,
      "incomplete" => :incomplete,
      "error" => :error,
      "mystery" => :unknown
    }

    for {wire, canonical} <- expected do
      assert stop_metadata(%{finish_reason: wire}).finish_reason == canonical
    end
  end

  test "does not emit token usage without usage data" do
    assert :ok = Telemetry.emit_token_usage(@model, nil)
    refute_received {:telemetry_event, [:req_llm, :token_usage], _, _}

    assert :ok = Telemetry.emit_token_usage(@model, %{input_tokens: 1, total_cost: 0.5})

    assert_receive {:telemetry_event, [:req_llm, :token_usage], measurements,
                    %{model: @model, provider: :openai}}

    assert measurements == %{
             tokens: %{input_tokens: 1, total_cost: 0.5},
             cost: 0.5,
             total_cost: 0.5
           }
  end
end

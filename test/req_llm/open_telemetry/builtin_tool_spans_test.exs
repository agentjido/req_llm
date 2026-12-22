defmodule ReqLLM.OpenTelemetry.BuiltinToolSpansTest do
  use ExUnit.Case, async: false

  alias ReqLLM.OpenTelemetry

  defmodule MinimalAdapter do
    @behaviour ReqLLM.OpenTelemetry.Adapter

    @impl true
    def available?, do: true

    @impl true
    def start_span(name, attributes, config) do
      span = make_ref()
      send(config[:test_pid], {:start_span, span, name, attributes})
      span
    end

    @impl true
    def set_attributes(span, attributes, config) do
      send(config[:test_pid], {:set_attributes, span, attributes})
      :ok
    end

    @impl true
    def add_event(span, name, attributes, config) do
      send(config[:test_pid], {:add_event, span, name, attributes})
      :ok
    end

    @impl true
    def set_status(span, status, message, config) do
      send(config[:test_pid], {:set_status, span, status, message})
      :ok
    end

    @impl true
    def end_span(span, config) do
      send(config[:test_pid], {:end_span, span})
      :ok
    end
  end

  @model %LLMDB.Model{id: "gpt-5", provider: :openai}

  setup do
    handler_id = %{bridge: "builtin-tool-spans-#{System.unique_integer([:positive])}"}
    assert :ok = OpenTelemetry.attach(handler_id, adapter: MinimalAdapter, test_pid: self())
    on_exit(fn -> OpenTelemetry.detach(handler_id) end)
    {:ok, handler_id: handler_id}
  end

  defp start_request(request_id) do
    :telemetry.execute(
      [:req_llm, :request, :start],
      %{system_time: System.system_time()},
      %{request_id: request_id, operation: :chat, provider: :openai, model: @model}
    )

    assert_receive {:start_span, span, "chat gpt-5", _attributes}, 1_000
    span
  end

  defp stop_request(request_id, extra) do
    :telemetry.execute(
      [:req_llm, :request, :stop],
      %{duration: 1},
      Map.merge(
        %{request_id: request_id, operation: :chat, provider: :openai, model: @model},
        extra
      )
    )
  end

  test "a map handler id is registered privately and still tracks its own spans", %{
    handler_id: handler_id
  } do
    refute Enum.any?(
             :telemetry.list_handlers([:req_llm, :request, :start]),
             &(&1.id == handler_id)
           )

    span = start_request("req-map-id")
    assert OpenTelemetry.prune_stale_spans(handler_id, 60_000) == 0

    stop_request("req-map-id", %{finish_reason: :stop})
    assert_receive {:end_span, ^span}, 1_000
  end

  test "falls back to sibling spans when the adapter has no child-span callbacks" do
    span = start_request("req-builtin")

    tool_calls = [
      %{
        "id" => "ws_ok",
        "type" => "function",
        "function" => %{
          "name" => "web_search_call",
          "arguments" => ~s({"query":"otel"}),
          "builtin?" => true
        }
      },
      %{
        "type" => "function",
        "metadata" => %{"status" => "failed"},
        "function" => %{"name" => "file_search_call", "arguments" => "{oops", "builtin?" => true}
      },
      %{"id" => "ws_nameless", "builtin?" => true, "function" => %{"arguments" => "{}"}}
    ]

    stop_request("req-builtin", %{
      finish_reason: :stop,
      response_payload: %{"message" => %{"tool_calls" => tool_calls}},
      builtin_tool_timing: %{"ws_ok" => %{start_unix_nano: 2_000, end_unix_nano: 1_000}}
    })

    assert_receive {:set_attributes, ^span, _attributes}, 1_000

    assert_receive {:start_span, ok_span, "execute_tool web_search_call", ok_attributes}, 1_000
    assert ok_attributes[:"gen_ai.tool.call.id"] == "ws_ok"
    assert Jason.decode!(ok_attributes[:"gen_ai.tool.call.arguments"]) == %{"query" => "otel"}
    assert_receive {:end_span, ^ok_span}, 1_000

    assert_receive {:start_span, failed_span, "execute_tool file_search_call", failed_attributes},
                   1_000

    assert failed_attributes[:"gen_ai.tool.call.id"] == nil
    assert failed_attributes[:"error.type"] == "failed"
    refute Map.has_key?(failed_attributes, :"gen_ai.tool.call.arguments")

    assert_receive {:set_status, ^failed_span, :error, "builtin tool call failed"}, 1_000
    assert_receive {:end_span, ^failed_span}, 1_000

    assert_receive {:end_span, ^span}, 1_000
    refute_received {:start_span, _span, "execute_tool" <> _, _attributes}
    refute_received {:set_status, ^span, :error, _message}
  end

  test "marks a request that finished with an error reason as failed" do
    span = start_request("req-error-finish")

    stop_request("req-error-finish", %{finish_reason: :error})

    assert_receive {:set_status, ^span, :error, "request failed"}, 1_000
    assert_receive {:end_span, ^span}, 1_000
  end
end

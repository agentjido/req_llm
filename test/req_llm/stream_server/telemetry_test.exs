defmodule ReqLLM.StreamServer.TelemetryProvider do
  @behaviour ReqLLM.Provider

  alias ReqLLM.StreamChunk

  def decode_stream_event(%{data: %{"type" => "thinking", "text" => text}}, _model) do
    [StreamChunk.thinking(text)]
  end

  def decode_stream_event(%{data: %{"type" => "content", "text" => text}}, _model) do
    [StreamChunk.text(text)]
  end

  def decode_stream_event(
        %{data: %{"type" => "meta", "usage" => usage, "reasoning_details" => details}},
        _model
      ) do
    [StreamChunk.meta(%{usage: usage, reasoning_details: details})]
  end

  def decode_stream_event(
        %{data: %{"type" => "tool_call", "name" => name, "id" => id, "index" => index}},
        _model
      ) do
    [StreamChunk.tool_call(name, %{}, %{id: id, index: index})]
  end

  def decode_stream_event(
        %{data: %{"type" => "tool_call_args", "index" => index, "fragment" => fragment}},
        _model
      ) do
    [StreamChunk.meta(%{tool_call_args: %{index: index, fragment: fragment}})]
  end

  def decode_stream_event(
        %{data: %{"type" => "builtin_start", "id" => id, "started_at" => started_at}},
        _model
      ) do
    [
      StreamChunk.meta(%{
        builtin_tool_started: %{
          id: id,
          name: "web_search_call",
          index: 0,
          started_at_unix_nano: started_at
        }
      })
    ]
  end

  def decode_stream_event(
        %{data: %{"type" => "builtin_done", "id" => id, "done_at" => done_at}},
        _model
      ) do
    [
      StreamChunk.tool_call("web_search_call", %{"query" => "elixir telemetry"}, %{
        id: id,
        index: 0,
        builtin?: true,
        done_at_unix_nano: done_at
      })
    ]
  end

  def decode_stream_event(
        %{data: %{"type" => "builtin_start_string_keys", "id" => id, "started_at" => started_at}},
        _model
      ) do
    [
      StreamChunk.meta(%{
        "builtin_tool_started" => %{
          "id" => id,
          "name" => "web_search_call",
          "index" => 0,
          "started_at_unix_nano" => started_at
        }
      })
    ]
  end

  def decode_stream_event(
        %{data: %{"type" => "builtin_done_string_keys", "id" => id, "done_at" => done_at}},
        _model
      ) do
    [
      StreamChunk.tool_call("web_search_call", %{"query" => "elixir telemetry"}, %{
        "id" => id,
        "index" => 0,
        "builtin?" => true,
        "done_at_unix_nano" => done_at
      })
    ]
  end

  def decode_stream_event(
        %{data: %{"type" => "finish", "finish_reason" => finish_reason}},
        _model
      ) do
    [StreamChunk.meta(%{finish_reason: finish_reason})]
  end

  def decode_stream_event(_event, _model), do: []

  def prepare_request(_op, _model, _data, _opts), do: {:error, :not_implemented}
  def attach(_req, _model, _opts), do: {:error, :not_implemented}
  def encode_body(_req), do: {:error, :not_implemented}
  def decode_response(_resp), do: {:error, :not_implemented}
end

defmodule ReqLLM.StreamServer.TelemetryTest do
  use ExUnit.Case, async: false

  import ReqLLM.Context
  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.StreamServer

  @events [
    [:req_llm, :request, :start],
    [:req_llm, :request, :retry],
    [:req_llm, :request, :stop],
    [:req_llm, :request, :exception],
    [:req_llm, :reasoning, :start],
    [:req_llm, :reasoning, :update],
    [:req_llm, :reasoning, :stop],
    [:req_llm, :token_usage]
  ]

  setup do
    Process.flag(:trap_exit, true)
    test_pid = self()
    suffix = System.unique_integer([:positive])

    Enum.each(@events, fn event ->
      :telemetry.attach(
        "#{inspect(event)}-#{suffix}",
        event,
        fn name, measurements, metadata, _ ->
          send(test_pid, {:telemetry_event, name, measurements, metadata})
        end,
        nil
      )
    end)

    on_exit(fn ->
      Enum.each(@events, fn event ->
        :telemetry.detach("#{inspect(event)}-#{suffix}")
      end)
    end)

    :ok
  end

  test "buffers retry timing until telemetry context is installed" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)

    retry = %{
      attempt: 1,
      next_attempt: 2,
      max_retries: 3,
      delay: 25,
      duration: 100,
      http_status: 429
    }

    StreamServer.retry_event(server, retry)

    assert :sys.get_state(server).pending_retry_events == [retry]
    refute_received {:telemetry_event, [:req_llm, :request, :retry], _, _}

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")])],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    assert_receive {:telemetry_event, [:req_llm, :request, :retry], measurements, metadata}
    assert measurements.duration == 100
    assert metadata.request_id == telemetry_context.request_id
    assert metadata.retry.attempt == 1
    assert metadata.retry.next_attempt == 2
    assert metadata.retry.delay == 25
    assert metadata.retry.http_status == 429

    StreamServer.cancel(server)
  end

  test "emits a structured streaming timeout exception" do
    model = reasoning_model()

    server =
      start_server(
        provider_mod: ReqLLM.StreamServer.TelemetryProvider,
        model: model,
        total_timeout: 50
      )

    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")]), total_timeout: 50],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)
    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    assert %ReqLLM.Error.API.Timeout{kind: :total, timeout: 50} = metadata.error

    assert_receive {:telemetry_event, [:req_llm, :request, :exception], _, exception_metadata}
    assert exception_metadata.request_id == telemetry_context.request_id
    assert exception_metadata.finish_reason == :error
    assert exception_metadata.error == metadata.error
    refute_received {:telemetry_event, [:req_llm, :request, :stop], _, _}
  end

  test "buffers fast HTTP events until streaming telemetry context is installed" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    task = mock_http_task(server)

    :sys.replace_state(server, fn state ->
      %{state | telemetry_pending?: true, status: :streaming}
    end)

    StreamServer.http_event(server, {:status, 200})

    producer =
      Task.async(fn ->
        StreamServer.http_event(
          server,
          {:data, "data: #{Jason.encode!(%{"type" => "content", "text" => "answer"})}\n\n"}
        )

        StreamServer.http_event(
          server,
          {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => "stop"})}\n\n"}
        )

        StreamServer.http_event(server, :done)
      end)

    assert %{pending_http_events: [_, _]} = await_pending_http_events(server, 2)
    assert Process.alive?(producer.pid)

    refute_received {:telemetry_event, [:req_llm, :request, :start], _, _}
    refute_received {:telemetry_event, [:req_llm, :request, :stop], _, _}

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")])],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)
    assert :ok = Task.await(producer)
    send(server, {:EXIT, task.pid, :normal})
    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    assert metadata.finish_reason == :stop

    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, start_meta}
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, stop_meta}
    assert stop_meta.request_id == start_meta.request_id
    assert stop_meta.finish_reason == :stop
    refute Map.has_key?(stop_meta, :builtin_tool_timing)

    StreamServer.cancel(server)
  end

  test "emits streaming request, reasoning, and token usage events with shared request_id" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")]), reasoning_effort: :high],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{
        "thinking" => %{"type" => "enabled", "budget_tokens" => 4096}
      })

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    StreamServer.http_event(server, {:status, 200})

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "thinking", "text" => "thinking"})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "content", "text" => "answer"})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "meta", "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "completion_tokens_details" => %{"reasoning_tokens" => 3}}, "reasoning_details" => [%{"signature" => "sig"}]})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => "stop"})}\n\n"}
    )

    StreamServer.http_event(server, :done)

    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    assert metadata.finish_reason == :stop
    assert metadata.request_id

    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, request_start}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :start], _, reasoning_start}

    updates =
      Enum.map(1..3, fn _ ->
        receive do
          {:telemetry_event, [:req_llm, :reasoning, :update], _, metadata} -> metadata
        after
          500 -> flunk("expected reasoning update event")
        end
      end)

    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, request_stop}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :stop], _, reasoning_stop}

    assert_receive {:telemetry_event, [:req_llm, :token_usage], token_measurements,
                    token_metadata}

    request_id = request_start.request_id

    assert reasoning_start.request_id == request_id
    assert Enum.all?(updates, &(&1.request_id == request_id))
    assert request_stop.request_id == request_id
    assert reasoning_stop.request_id == request_id
    assert token_metadata.request_id == request_id

    assert Enum.sort(Enum.map(updates, & &1.milestone)) ==
             Enum.sort([:content_started, :details_available, :usage_updated])

    assert request_stop.reasoning.reasoning_tokens == 3
    assert request_stop.reasoning.channel == :content_and_usage
    assert token_measurements.tokens.reasoning == 3

    StreamServer.cancel(server)
  end

  test "emits streamed output message with reconstructed tool call arguments" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("weather")]), telemetry: [payloads: :raw]],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "tool_call", "name" => "get_weather", "id" => "call_weather", "index" => 0})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "tool_call_args", "index" => 0, "fragment" => ~s({"location")})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "tool_call_args", "index" => 0, "fragment" => ~s(:"Paris"})})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => "stop"})}\n\n"}
    )

    StreamServer.http_event(server, :done)

    assert {:ok, _metadata} = StreamServer.await_metadata(server, 500)
    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, stop_meta}

    [tool_call] = stop_meta.response_payload.message.tool_calls
    assert ReqLLM.ToolCall.args_map(tool_call) == %{"location" => "Paris"}

    output_attrs =
      ReqLLM.OpenTelemetry.Content.response_attributes(%{
        response_payload: stop_meta.response_payload,
        finish_reason: stop_meta.finish_reason
      })

    [output_message] = Enum.map(output_attrs["gen_ai.output.messages"], &Jason.decode!/1)

    assert %{
             "type" => "tool_call",
             "id" => "call_weather",
             "name" => "get_weather",
             "arguments" => %{"location" => "Paris"}
           } in output_message["parts"]

    StreamServer.cancel(server)
  end

  test "emits builtin tool timing without leaking internal timing fields" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("search docs")]), telemetry: [payloads: :raw]],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "builtin_start", "id" => "ws_1", "started_at" => 1_000})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "builtin_done", "id" => "ws_1", "done_at" => 2_000})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => "stop"})}\n\n"}
    )

    StreamServer.http_event(server, :done)

    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    refute Map.has_key?(metadata, :builtin_tool_started)
    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, stop_meta}

    assert stop_meta.builtin_tool_timing == %{
             "ws_1" => %{start_unix_nano: 1_000, end_unix_nano: 2_000}
           }

    [tool_call] = stop_meta.response_payload.message.tool_calls
    assert ReqLLM.ToolCall.builtin?(tool_call)

    assert {:ok, %ReqLLM.StreamChunk{type: :meta, metadata: start_meta}} =
             StreamServer.next(server)

    assert start_meta == %{
             builtin_tool_started: %{id: "ws_1", name: "web_search_call", index: 0}
           }

    assert {:ok, %ReqLLM.StreamChunk{type: :tool_call, metadata: tool_meta}} =
             StreamServer.next(server)

    refute Map.has_key?(tool_meta, :done_at_unix_nano)

    assert {:ok, %ReqLLM.StreamChunk{type: :meta, metadata: finish_meta}} =
             StreamServer.next(server)

    assert finish_meta.finish_reason == "stop"
    assert :halt = StreamServer.next(server)
  end

  test "captures builtin tool timing from string-keyed internal metadata" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("search docs")]), telemetry: [payloads: :raw]],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "builtin_start_string_keys", "id" => "ws_1", "started_at" => 1_000})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "builtin_done_string_keys", "id" => "ws_1", "done_at" => 2_000})}\n\n"}
    )

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => "stop"})}\n\n"}
    )

    StreamServer.http_event(server, :done)

    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    refute Map.has_key?(metadata, "builtin_tool_started")
    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, stop_meta}

    assert stop_meta.builtin_tool_timing == %{
             "ws_1" => %{start_unix_nano: 1_000, end_unix_nano: 2_000}
           }

    assert {:ok, %ReqLLM.StreamChunk{type: :meta, metadata: start_meta}} =
             StreamServer.next(server)

    assert start_meta == %{
             builtin_tool_started: %{id: "ws_1", name: "web_search_call", index: 0}
           }
  end

  test "emits cancelled terminal events without request exception" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")]), reasoning_effort: :high],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{"thinking" => %{"type" => "enabled"}})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "thinking", "text" => "thinking"})}\n\n"}
    )

    assert :ok = StreamServer.cancel(server)

    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :update], _, update_meta}
    assert update_meta.milestone == :content_started
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, stop_meta}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :stop], _, reasoning_stop_meta}
    refute_received {:telemetry_event, [:req_llm, :request, :exception], _, _}
    assert stop_meta.finish_reason == :cancelled
    assert reasoning_stop_meta.milestone == :cancelled
  end

  test "emits request exception for streaming failures" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")]), reasoning_effort: :high],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{"thinking" => %{"type" => "enabled"}})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    usage = %{"prompt_tokens" => 7, "completion_tokens" => 3, "total_tokens" => 10}

    StreamServer.http_event(
      server,
      {:data,
       "data: #{Jason.encode!(%{"type" => "meta", "usage" => usage, "reasoning_details" => []})}\n\n"}
    )

    StreamServer.http_event(server, {:error, :boom})

    assert {:ok, metadata} = StreamServer.await_metadata(server, 200)
    assert metadata.error == :boom
    assert metadata.usage.input_tokens == 7
    assert metadata.usage.output_tokens == 3

    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :request, :exception], _, exception_meta}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :stop], _, reasoning_stop_meta}
    assert_receive {:telemetry_event, [:req_llm, :token_usage], token_measurements, _}
    refute_received {:telemetry_event, [:req_llm, :request, :stop], _, _}
    assert exception_meta.finish_reason == :error
    assert exception_meta.usage.input_tokens == 7
    assert exception_meta.usage.output_tokens == 3
    assert token_measurements.tokens.input_tokens == 7
    assert token_measurements.tokens.output_tokens == 3
    assert reasoning_stop_meta.milestone == :error

    StreamServer.cancel(server)
  end

  test "reports the same canonical finish reason in public metadata and telemetry" do
    model = reasoning_model()
    server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
    _task = mock_http_task(server)

    telemetry_context =
      model
      |> ReqLLM.Telemetry.new_context(
        [context: ReqLLM.Context.new([user("hello")]), reasoning_effort: :high],
        mode: :stream,
        transport: :finch,
        operation: :chat
      )
      |> ReqLLM.Telemetry.start_request(%{"thinking" => %{"type" => "enabled"}})

    assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

    StreamServer.http_event(
      server,
      {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => "tool_use"})}\n\n"}
    )

    StreamServer.http_event(server, :done)

    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    assert metadata.finish_reason == :tool_calls

    assert_receive {:telemetry_event, [:req_llm, :request, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :start], _, _}
    assert_receive {:telemetry_event, [:req_llm, :request, :stop], _, stop_meta}
    assert_receive {:telemetry_event, [:req_llm, :reasoning, :stop], _, reasoning_stop_meta}

    assert stop_meta.finish_reason == :tool_calls
    assert reasoning_stop_meta.milestone == :tool_calls

    StreamServer.cancel(server)
  end

  test "canonicalizes every provider finish reason string in metadata and on the telemetry stop event" do
    expected = %{
      "length" => :length,
      "tool_calls" => :tool_calls,
      "cancelled" => :cancelled,
      "incomplete" => :incomplete,
      "stop" => :stop,
      "tool_use" => :tool_calls,
      "content_filter" => :content_filter,
      "error" => :error,
      "end_turn" => :stop,
      "max_tokens" => :length,
      "max_output_tokens" => :length,
      "completed" => :stop,
      "SAFETY" => :unknown
    }

    for {wire, canonical} <- expected do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4o"}
      server = start_server(provider_mod: ReqLLM.StreamServer.TelemetryProvider, model: model)
      _task = mock_http_task(server)

      telemetry_context =
        model
        |> ReqLLM.Telemetry.new_context([context: ReqLLM.Context.new([user("hello")])],
          mode: :stream,
          transport: :finch,
          operation: :chat
        )
        |> ReqLLM.Telemetry.start_request(%{})

      request_id = telemetry_context.request_id
      assert :ok = StreamServer.set_telemetry_context(server, telemetry_context)

      StreamServer.http_event(
        server,
        {:data, "data: #{Jason.encode!(%{"type" => "finish", "finish_reason" => wire})}\n\n"}
      )

      StreamServer.http_event(server, :done)
      assert {:ok, %{finish_reason: ^canonical}} = StreamServer.await_metadata(server, 500)

      assert_receive {:telemetry_event, [:req_llm, :request, :stop], _,
                      %{request_id: ^request_id} = stop_meta}

      assert stop_meta.finish_reason == canonical
      StreamServer.cancel(server)
    end
  end

  defp reasoning_model do
    %LLMDB.Model{
      provider: :anthropic,
      id: "test-reasoning-model",
      capabilities: %{reasoning: %{enabled: true}}
    }
  end

  defp await_pending_http_events(server, count, attempts \\ 100)

  defp await_pending_http_events(_server, _count, 0) do
    flunk("pending HTTP events were not buffered")
  end

  defp await_pending_http_events(server, count, attempts) do
    state = :sys.get_state(server)

    if length(state.pending_http_events) >= count do
      state
    else
      Process.sleep(5)
      await_pending_http_events(server, count, attempts - 1)
    end
  end
end

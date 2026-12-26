defmodule ReqLLM.StreamServer.StreamingTest do
  @moduledoc """
  StreamServer streaming behavior tests.

  Covers:
  - Backpressure handling
  - SSE edge cases (large events, incomplete events, multi-line events)
  - SSE buffer flushing on stream finalization
  - Default finish_reason metadata
  - Timeout handling

  Uses mocked HTTP tasks and the shared MockProvider for isolated testing.
  """

  use ExUnit.Case, async: true

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.StreamServer

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "backpressure handling" do
    test "bounds queued chunks and fixture data until consumer demand resumes" do
      server = start_server(high_watermark: 1, fixture_path: "unused-stream-fixture.json")
      parent = self()

      events =
        for text <- ["one", "two", "three"] do
          {text, ~s(data: {"choices": [{"delta": {"content": "#{text}"}}]}\n\n)}
        end

      producer =
        Task.async(fn ->
          Enum.each(events, fn {text, event} ->
            send(parent, {:producer_sending, text})
            :ok = StreamServer.http_event(server, {:data, event})
            send(parent, {:producer_acknowledged, text})
          end)
        end)

      expected_raw_bytes =
        Enum.reduce(events, 0, fn {text, event}, raw_bytes ->
          assert_receive {:producer_sending, ^text}
          expected_raw_bytes = raw_bytes + byte_size(event)
          assert :ok = wait_for_backpressure(server, expected_raw_bytes)
          refute_received {:producer_acknowledged, ^text}

          assert {:ok, chunk} = StreamServer.next(server, 100)
          assert chunk.text == text
          assert_receive {:producer_acknowledged, ^text}

          expected_raw_bytes
        end)

      assert expected_raw_bytes ==
               Enum.sum(Enum.map(events, fn {_text, event} -> byte_size(event) end))

      assert :ok = Task.await(producer)
      assert :ok = StreamServer.http_event(server, :done)
      assert :halt = StreamServer.next(server, 100)

      StreamServer.cancel(server)
    end

    test "cancellation releases a suspended producer" do
      server = start_server(high_watermark: 1)
      first = ~s(data: {"choices": [{"delta": {"content": "first"}}]}\n\n)
      second = ~s(data: {"choices": [{"delta": {"content": "second"}}]}\n\n)
      first_producer = Task.async(fn -> StreamServer.http_event(server, {:data, first}) end)

      assert :ok = wait_for_backpressure(server)

      second_producer = Task.async(fn -> StreamServer.http_event(server, {:data, second}) end)
      assert :ok = wait_for_pending_http_call(server)

      assert :ok = StreamServer.cancel(server)
      assert :ok = Task.await(first_producer)
      assert :ok = Task.await(second_producer)
    end

    test "consumer termination releases a suspended producer" do
      server = start_server(high_watermark: 1)

      consumer =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert :ok = StreamServer.monitor_consumer(server, consumer)

      event = ~s(data: {"choices": [{"delta": {"content": "blocked"}}]}\n\n)
      producer = Task.async(fn -> StreamServer.http_event(server, {:data, event}) end)
      server_ref = Process.monitor(server)

      assert :ok = wait_for_backpressure(server)
      Process.exit(consumer, :cancelled)

      assert :ok = Task.await(producer)
      assert_receive {:DOWN, ^server_ref, :process, ^server, :normal}
    end

    test "telemetry deferral cannot bypass the watermark" do
      server = start_server(high_watermark: 2)
      :sys.replace_state(server, &%{&1 | telemetry_pending?: true})

      event = """
      data: {"choices": [{"delta": {"content": "one"}}]}

      data: {"choices": [{"delta": {"content": "two"}}]}

      data: {"choices": [{"delta": {"content": "three"}}]}

      """

      producer = Task.async(fn -> StreamServer.http_event(server, {:data, event}) end)

      assert :ok = wait_for_telemetry_backpressure(server)
      assert Process.alive?(producer.pid)

      assert :ok = StreamServer.set_telemetry_context(server, nil)
      assert Process.alive?(producer.pid)

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.text == "one"
      assert Process.alive?(producer.pid)

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.text == "two"
      assert :ok = Task.await(producer)

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.text == "three"

      StreamServer.cancel(server)
    end
  end

  describe "SSE edge cases" do
    test "handles very large SSE event" do
      server = start_server()

      large_content = String.duplicate("x", 200_000)
      large_json = Jason.encode!(%{"choices" => [%{"delta" => %{"content" => large_content}}]})
      sse_event = "data: #{large_json}\n\n"

      StreamServer.http_event(server, {:data, sse_event})

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.type == :content
      assert chunk.text == large_content
    end

    test "handles incomplete event at stream end" do
      server = start_server()

      StreamServer.http_event(server, {:data, "data: {\"partial"})
      StreamServer.http_event(server, :done)

      assert :halt = StreamServer.next(server, 100)
    end

    test "handles multiple incomplete fragments before completion" do
      server = start_server()

      StreamServer.http_event(server, {:data, "data: {\"cho"})
      StreamServer.http_event(server, {:data, "ices\": [{\"del"})
      StreamServer.http_event(server, {:data, "ta\": {\"content\""})
      StreamServer.http_event(server, {:data, ": \"hello\"}}"})
      StreamServer.http_event(server, {:data, "]}\n\n"})

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.type == :content
      assert chunk.text == "hello"
    end

    test "handles SSE event with multiple data: lines" do
      server = start_server()

      sse_event =
        ~s(data: {"choices": [{"delta": \n) <>
          ~s(data: {"content": "multiline content"}}]}\n\n)

      StreamServer.http_event(server, {:data, sse_event})

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.type == :content
      assert chunk.text == "multiline content"
    end
  end

  describe "SSE buffer flushing on finalize" do
    test "flushes buffered event missing trailing blank line on :done" do
      server = start_server()

      sse_without_terminator = ~s(data: {"choices": [{"delta": {"content": "buffered"}}]}\n)
      StreamServer.http_event(server, {:data, sse_without_terminator})
      StreamServer.http_event(server, :done)

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.type == :content
      assert chunk.text == "buffered"
      assert :halt = StreamServer.next(server, 100)
    end

    test "flushes buffered event split across chunks without trailing blank line" do
      server = start_server()

      StreamServer.http_event(server, {:data, "data: {\"cho"})

      StreamServer.http_event(
        server,
        {:data, "ices\": [{\"delta\": {\"content\": \"split\"}}]}\n"}
      )

      StreamServer.http_event(server, :done)

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.type == :content
      assert chunk.text == "split"
      assert :halt = StreamServer.next(server, 100)
    end

    test "noop when protocol state is empty at finalize" do
      server = start_server()

      sse_data = ~s(data: {"choices": [{"delta": {"content": "complete"}}]}\n\n)
      StreamServer.http_event(server, {:data, sse_data})
      StreamServer.http_event(server, :done)

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.text == "complete"
      assert :halt = StreamServer.next(server, 100)
    end
  end

  describe "finish_reason metadata" do
    test "defaults to :stop when provider sends termination event without finish_reason" do
      server = start_server()

      sse_data = ~s(data: {"choices": [{"delta": {"content": "hi"}}]}\n\n)
      done_event = "data: [DONE]\n\n"

      StreamServer.http_event(server, {:data, sse_data})
      StreamServer.http_event(server, {:data, done_event})
      StreamServer.http_event(server, :done)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
      assert metadata.finish_reason == :stop
    end

    test "defaults to :stop when buffered done event is missing trailing blank line" do
      server = start_server()

      StreamServer.http_event(server, {:data, "data: [DONE]\n"})
      StreamServer.http_event(server, :done)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
      assert metadata.finish_reason == :stop
    end

    test "sets finish_reason to :incomplete when stream ends without termination event" do
      server = start_server()

      sse_data = ~s(data: {"choices": [{"delta": {"content": "hi"}}]}\n\n)
      StreamServer.http_event(server, {:data, sse_data})
      StreamServer.http_event(server, :done)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
      assert metadata.finish_reason == :incomplete
    end

    test "converts a provider-supplied finish_reason to its canonical atom" do
      server = start_server()

      sse_data = ~s(data: {"choices": [{"delta": {"content": "hi"}}]}\n\n)
      finish_json = Jason.encode!(%{"choices" => [%{"finish_reason" => "tool_use"}]})
      finish_event = "data: #{finish_json}\n\n"

      StreamServer.http_event(server, {:data, sse_data})
      StreamServer.http_event(server, {:data, finish_event})
      StreamServer.http_event(server, :done)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
      assert metadata.finish_reason == :tool_calls
    end
  end

  describe "timeout handling" do
    test "total timeout finalizes the stream and stops its transport" do
      server = start_server(total_timeout: 60)
      task = mock_http_task(server)
      :ok = StreamServer.set_telemetry_context(server, nil)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
      assert metadata.finish_reason == :error

      assert %ReqLLM.Error.API.Timeout{kind: :total, timeout: 60} = metadata.error

      assert {:error, %ReqLLM.Error.API.Timeout{kind: :total, timeout: 60}} =
               StreamServer.next(server, 100)

      refute Process.alive?(task.pid)
    end

    test "total timeout stops streaming retries" do
      test_pid = self()
      server = start_server(total_timeout: 80)

      task =
        Task.async(fn ->
          stream_fun = fn _request, _finch_name, acc, _callback, _opts ->
            send(test_pid, :stream_budget_attempt)

            receive do
              :return_transport_error -> {:error, %Mint.TransportError{reason: :closed}, acc}
            end
          end

          ReqLLM.Streaming.Retry.stream(
            Finch.build(:post, "https://example.com/stream"),
            ReqLLM.Finch,
            :ok,
            fn _event, acc -> acc end,
            [max_retries: 3, receive_timeout: 1_000],
            stream_fun
          )
        end)

      task_ref = Process.monitor(task.pid)
      StreamServer.attach_http_task(server, task.pid)

      assert_receive :stream_budget_attempt, 1_000
      send(task.pid, :return_transport_error)
      assert_receive :stream_budget_attempt, 1_000
      :ok = StreamServer.set_telemetry_context(server, nil)
      assert {:ok, metadata} = StreamServer.await_metadata(server, 1_000)
      assert %ReqLLM.Error.API.Timeout{kind: :total, timeout: 80} = metadata.error

      assert_receive {:DOWN, ^task_ref, :process, task_pid, :cancelled}
                     when task_pid == task.pid,
                     1_000

      refute_received :stream_budget_attempt
    end

    test "stream idle timeout finalizes after semantic inactivity" do
      server = start_server(stream_idle_timeout: 60)
      task = mock_http_task(server)
      :ok = StreamServer.set_telemetry_context(server, nil)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
      assert metadata.finish_reason == :error

      assert %ReqLLM.Error.API.Timeout{kind: :stream_idle, timeout: 60} = metadata.error

      assert {:error, %ReqLLM.Error.API.Timeout{kind: :stream_idle, timeout: 60}} =
               StreamServer.next(server, 100)

      refute Process.alive?(task.pid)
    end

    test "semantic progress resets the stream idle budget" do
      server = start_server(stream_idle_timeout: 300)
      _task = mock_http_task(server)
      :ok = StreamServer.set_telemetry_context(server, nil)

      Process.sleep(200)

      StreamServer.http_event(
        server,
        {:data, ~s(data: {"choices": [{"delta": {"content": "progress"}}]}\n\n)}
      )

      assert {:error, :timeout} = StreamServer.await_metadata(server, 150)
      assert {:ok, chunk} = StreamServer.next(server, 80)
      assert chunk.text == "progress"

      assert {:ok, metadata} = StreamServer.await_metadata(server, 1_000)
      assert %ReqLLM.Error.API.Timeout{kind: :stream_idle} = metadata.error
    end

    test "keepalive metadata does not reset the stream idle budget" do
      server = start_server(stream_idle_timeout: 70)
      _task = mock_http_task(server)
      :ok = StreamServer.set_telemetry_context(server, nil)

      for _iteration <- 1..3 do
        Process.sleep(18)
        StreamServer.http_event(server, {:data, ~s(data: {"event": "keepalive"}\n\n)})
      end

      assert {:ok, metadata} = StreamServer.await_metadata(server, 40)
      assert %ReqLLM.Error.API.Timeout{kind: :stream_idle, timeout: 70} = metadata.error
    end

    test "next/2 respects timeout parameter" do
      server = start_server()
      _task = mock_http_task(server)
      timeout = 5_000

      timeout_task = Task.async(fn -> StreamServer.next(server, timeout) end)
      assert :ok = await_waiting_callers(server, [:next])

      assert %{waiting_callers: [waiting_caller]} = :sys.get_state(server)

      assert %{timer: timer, timeout: ^timeout, token: token, type: :next} = waiting_caller
      assert Process.read_timer(timer) in 1..timeout
      assert nil == Task.yield(timeout_task, 0)

      send(server, {:caller_timeout, token})
      assert {:error, :timeout} = Task.await(timeout_task, 5_000)

      StreamServer.cancel(server)
    end

    test "await_metadata/2 respects timeout parameter" do
      server = start_server()
      _task = mock_http_task(server)
      timeout = 5_000

      timeout_task = Task.async(fn -> StreamServer.await_metadata(server, timeout) end)
      assert :ok = await_waiting_callers(server, [:metadata])

      assert %{waiting_callers: [waiting_caller]} = :sys.get_state(server)

      assert %{timer: timer, timeout: ^timeout, token: token, type: :metadata} = waiting_caller
      assert Process.read_timer(timer) in 1..timeout
      assert nil == Task.yield(timeout_task, 0)

      send(server, {:caller_timeout, token})
      assert {:error, :timeout} = Task.await(timeout_task, 5_000)

      StreamServer.cancel(server)
    end

    test "await_metadata/2 resets a finite timeout on semantic progress" do
      server = start_server()
      _task = mock_http_task(server)

      timeout = 5_000
      metadata_task = Task.async(fn -> StreamServer.await_metadata(server, timeout) end)
      assert :ok = await_waiting_callers(server, [:metadata])

      for content <- ["one", "two"] do
        assert %{waiting_callers: [previous]} = :sys.get_state(server)

        StreamServer.http_event(
          server,
          {:data, ~s(data: {"choices": [{"delta": {"content": "#{content}"}}]}\n\n)}
        )

        assert %{waiting_callers: [current]} = :sys.get_state(server)
        refute current.token == previous.token
        refute current.timer == previous.timer
        assert Process.read_timer(current.timer) in 1..timeout

        send(server, {:caller_timeout, previous.token})
        assert %{waiting_callers: [^current]} = :sys.get_state(server)
      end

      StreamServer.http_event(server, :done)

      assert {:ok, metadata} = Task.await(metadata_task, timeout)
      assert metadata.finish_reason == :incomplete

      StreamServer.cancel(server)
    end

    test "next/2 returns structured timeout when transport error arrives late" do
      server = start_server()
      _task = mock_http_task(server)

      timeout_task =
        Task.async(fn ->
          StreamServer.next(server, 50)
        end)

      assert {:error, :timeout} = Task.await(timeout_task, 500)

      StreamServer.http_event(server, {:error, :transport_timeout})

      assert {:error, :transport_timeout} = StreamServer.next(server, 100)

      StreamServer.cancel(server)
    end
  end

  defp wait_for_backpressure(server, expected_raw_bytes \\ nil, attempts \\ 100)

  defp wait_for_backpressure(_server, _expected_raw_bytes, 0) do
    flunk("StreamServer did not apply backpressure")
  end

  defp wait_for_backpressure(server, expected_raw_bytes, attempts) do
    state = :sys.get_state(server)

    raw_bytes_match? = is_nil(expected_raw_bytes) or state.raw_bytes == expected_raw_bytes

    if state.blocked_http_event && :queue.len(state.queue) == 1 && raw_bytes_match? do
      :ok
    else
      Process.sleep(10)
      wait_for_backpressure(server, expected_raw_bytes, attempts - 1)
    end
  end

  defp wait_for_pending_http_call(server, attempts \\ 100)

  defp wait_for_pending_http_call(_server, 0) do
    flunk("StreamServer did not retain the pending HTTP call")
  end

  defp wait_for_pending_http_call(server, attempts) do
    state = :sys.get_state(server)

    if :queue.len(state.pending_http_calls) == 1 do
      :ok
    else
      Process.sleep(10)
      wait_for_pending_http_call(server, attempts - 1)
    end
  end

  defp wait_for_telemetry_backpressure(server, attempts \\ 100)

  defp wait_for_telemetry_backpressure(_server, 0) do
    flunk("StreamServer did not backpressure deferred telemetry events")
  end

  defp wait_for_telemetry_backpressure(server, attempts) do
    state = :sys.get_state(server)

    if state.blocked_http_event && length(state.pending_http_events) == 1 do
      :ok
    else
      Process.sleep(10)
      wait_for_telemetry_backpressure(server, attempts - 1)
    end
  end
end

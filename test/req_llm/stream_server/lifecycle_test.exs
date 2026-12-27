defmodule ReqLLM.StreamServer.LifecycleTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamServer

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  defp sse(content), do: ~s(data: {"choices": [{"delta": {"content": "#{content}"}}]}\n\n)
  defp sse_finish(reason), do: ~s(data: {"choices": [{"finish_reason": "#{reason}"}]}\n\n)

  describe "termination" do
    test "stops once a consumer has read both the terminal result and the metadata" do
      server = start_server()
      _task = mock_http_task(server)
      server_ref = Process.monitor(server)

      assert :ok = StreamServer.http_event(server, {:data, sse("only")})
      assert :ok = StreamServer.http_event(server, :done)

      assert {:ok, %StreamChunk{text: "only"}} = StreamServer.next(server, 1_000)
      assert :halt = StreamServer.next(server, 1_000)
      assert Process.alive?(server)

      assert {:ok, %{}} = StreamServer.await_metadata(server, 1_000)
      assert_receive {:DOWN, ^server_ref, :process, ^server, :normal}, 1_000
    end

    test "cleans up a finished stream whose chunks were never requested after metadata was read" do
      server = start_server(completion_cleanup_after: 10)
      _task = mock_http_task(server)
      server_ref = Process.monitor(server)

      assert :ok = StreamServer.http_event(server, {:data, sse("unread")})
      assert :ok = StreamServer.http_event(server, :done)
      assert {:ok, _metadata} = StreamServer.await_metadata(server, 1_000)

      assert_receive {:DOWN, ^server_ref, :process, ^server, :normal}, 1_000
    end

    test "completes normally when the HTTP task shuts down with a reason" do
      server = start_server()
      task = mock_http_task(server)

      assert :ok = StreamServer.http_event(server, {:data, sse("partial")})
      Process.exit(task.pid, {:shutdown, :connection_closed})

      assert {:ok, %StreamChunk{text: "partial"}} = StreamServer.next(server, 1_000)
      assert :halt = StreamServer.next(server, 1_000)
      assert {:ok, metadata} = StreamServer.await_metadata(server, 1_000)
      refute Map.has_key?(metadata, :error)
    end

    test "a cancelled transport ends the stream with a cancelled finish reason" do
      server = start_server()
      _task = mock_http_task(server)

      assert :ok = StreamServer.http_event(server, {:data, sse("dropped")})
      assert :ok = StreamServer.http_event(server, {:cancelled, :consumer_left})

      assert :halt = StreamServer.next(server, 1_000)
      assert {:ok, %{finish_reason: :cancelled}} = StreamServer.await_metadata(server, 1_000)
    end

    test "rejects in-process items that are not stream chunks" do
      server = start_server()
      _task = mock_http_task(server)

      assert :ok = StreamServer.in_process_event(server, {:chunk, %{text: "raw map"}})

      assert {:error, {:invalid_in_process_stream_item, %{text: "raw map"}}} =
               StreamServer.next(server, 1_000)

      assert {:ok, %{finish_reason: :error}} = StreamServer.await_metadata(server, 1_000)
    end
  end

  describe "backpressure" do
    test "queued producer calls are released in arrival order as the consumer reads" do
      server = start_server(high_watermark: 1)
      _task = mock_http_task(server)

      first = Task.async(fn -> StreamServer.http_event(server, {:data, sse("one")}) end)
      await_state(server, &(&1.blocked_http_event != nil))

      second = Task.async(fn -> StreamServer.http_event(server, {:data, sse("two")}) end)
      await_state(server, &(:queue.len(&1.pending_http_calls) == 1))

      done = Task.async(fn -> StreamServer.http_event(server, :done) end)
      await_state(server, &(:queue.len(&1.pending_http_calls) == 2))

      assert {:ok, %StreamChunk{text: "one"}} = StreamServer.next(server, 1_000)
      assert :ok = Task.await(first)
      await_state(server, &(&1.blocked_http_event != nil))
      assert Process.alive?(second.pid)

      assert {:ok, %StreamChunk{text: "two"}} = StreamServer.next(server, 1_000)
      assert :ok = Task.await(second)
      assert :ok = Task.await(done)
      assert :halt = StreamServer.next(server, 1_000)
    end

    test "a pending producer call that fails the stream releases every waiting producer" do
      server = start_server(high_watermark: 1)
      _task = mock_http_task(server)

      first = Task.async(fn -> StreamServer.http_event(server, {:data, sse("one")}) end)
      await_state(server, &(&1.blocked_http_event != nil))

      failure = Task.async(fn -> StreamServer.http_event(server, {:error, :connection_reset}) end)
      await_state(server, &(:queue.len(&1.pending_http_calls) == 1))

      late = Task.async(fn -> StreamServer.http_event(server, {:data, sse("late")}) end)
      await_state(server, &(:queue.len(&1.pending_http_calls) == 2))

      assert {:ok, %StreamChunk{text: "one"}} = StreamServer.next(server, 1_000)
      assert :ok = Task.await(first)
      assert :ok = Task.await(failure)
      assert :ok = Task.await(late)
      assert {:error, :connection_reset} = StreamServer.next(server, 1_000)
    end
  end

  describe "finish reasons" do
    test "public metadata canonicalizes common provider strings and keeps others as sent" do
      expected = %{
        "stop" => :stop,
        "length" => :length,
        "cancelled" => :cancelled,
        "incomplete" => :incomplete,
        "tool_calls" => "tool_calls",
        "tool_use" => "tool_use",
        "content_filter" => "content_filter",
        "end_turn" => "end_turn",
        "max_tokens" => "max_tokens",
        "completed" => "completed",
        "SAFETY" => "SAFETY"
      }

      for {wire, public} <- expected do
        server = start_server()
        _task = mock_http_task(server)

        assert :ok = StreamServer.http_event(server, {:data, sse_finish(wire)})
        assert :ok = StreamServer.http_event(server, :done)

        assert {:ok, %{finish_reason: ^public}} = StreamServer.await_metadata(server, 1_000)
        StreamServer.cancel(server)
      end
    end
  end

  defp await_state(server, predicate, attempts \\ 10_000)

  defp await_state(_server, _predicate, 0), do: flunk("StreamServer did not reach the state")

  defp await_state(server, predicate, attempts) do
    if predicate.(:sys.get_state(server)),
      do: :ok,
      else: await_state(server, predicate, attempts - 1)
  end
end

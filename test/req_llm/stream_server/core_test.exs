defmodule ReqLLM.StreamServer.CoreTest do
  @moduledoc """
  Core StreamServer functionality tests.

  Covers:
  - Basic initialization and operations
  - HTTP event processing
  - Token queuing and consumer interface

  Uses mocked HTTP tasks and the shared MockProvider for isolated testing.
  """

  use ExUnit.Case, async: true

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.StreamServer

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  describe "initialization and basic operations" do
    test "starts with correct initial state" do
      server = start_server()

      assert Process.alive?(server)

      assert :ok = StreamServer.cancel(server)
    end

    test "requires a positive high watermark" do
      assert_raise ArgumentError, ":high_watermark must be a positive integer, got: 0", fn ->
        start_server(high_watermark: 0)
      end
    end

    test "cancels stream resources when monitored consumer exits" do
      server = start_server()
      task = mock_http_task(server)

      {consumer, consumer_ref} = monitored_consumer(server)
      server_ref = Process.monitor(server)
      task_ref = Process.monitor(task.pid)

      Process.exit(consumer, :cancelled)
      assert_receive {:DOWN, ^consumer_ref, :process, ^consumer, :cancelled}

      assert_receive {:DOWN, ^server_ref, :process, ^server, :normal}
      assert_receive {:DOWN, ^task_ref, :process, task_pid, :cancelled} when task_pid == task.pid
    end

    test "keeps completed streams alive for metadata when consumer exits" do
      server = start_server()
      _task = mock_http_task(server)

      {consumer, consumer_ref} = monitored_consumer(server)

      sse_content = ~s(data: {"choices": [{"delta": {"content": "Done"}}]}\n\n)
      sse_done = ~s(data: [DONE]\n\n)
      assert :ok = GenServer.call(server, {:http_event, {:data, sse_content}})
      assert :ok = GenServer.call(server, {:http_event, {:data, sse_done}})
      assert :ok = GenServer.call(server, {:http_event, :done})

      send(consumer, :stop)
      assert_receive {:DOWN, ^consumer_ref, :process, ^consumer, :normal}

      assert {:ok, metadata} = StreamServer.await_metadata(server, 100)
      assert metadata.finish_reason == :stop

      StreamServer.cancel(server)
    end

    test "keeps failed streams alive for metadata when consumer exits" do
      server = start_server()
      _task = mock_http_task(server)

      {consumer, consumer_ref} = monitored_consumer(server)
      assert :ok = StreamServer.http_event(server, {:error, :connection_lost})

      send(consumer, :stop)
      assert_receive {:DOWN, ^consumer_ref, :process, ^consumer, :normal}

      assert Process.alive?(server)

      assert {:ok, metadata} = StreamServer.await_metadata(server, 100)
      assert metadata.finish_reason == :error
      assert metadata.error == :connection_lost

      StreamServer.cancel(server)
    end

    test "both cancellation calls succeed when the server exits with one call pending" do
      server = start_server()
      ref = Process.monitor(server)
      :ok = :sys.suspend(server)

      callers = for _ <- 1..2, do: Task.async(fn -> StreamServer.cancel(server) end)

      try do
        assert Enum.any?(1..500, fn _ ->
                 case Process.info(server, :message_queue_len) do
                   {:message_queue_len, 2} ->
                     true

                   _ ->
                     Process.sleep(1)
                     false
                 end
               end)
      after
        :ok = :sys.resume(server)
      end

      assert Task.await_many(callers) == [:ok, :ok]
      assert_receive {:DOWN, ^ref, :process, ^server, :normal}
    end

    test "cancel is idempotent after StreamServer exits normally" do
      server = start_server()
      ref = Process.monitor(server)

      assert :ok = StreamServer.cancel(server)
      assert_receive {:DOWN, ^ref, :process, ^server, :normal}
      assert :ok = StreamServer.cancel(server)
    end
  end

  describe "HTTP event processing" do
    test "processes status and headers events" do
      server = start_server([])
      _task = mock_http_task(server)

      assert :ok = GenServer.call(server, {:http_event, {:status, 200}})

      assert :ok =
               GenServer.call(
                 server,
                 {:http_event, {:headers, [{"content-type", "text/event-stream"}]}}
               )

      StreamServer.cancel(server)
    end

    test "processes simple SSE data chunks" do
      server = start_server([])
      _task = mock_http_task(server)

      sse_data = ~s(data: {"choices": [{"delta": {"content": "Hello"}}]}\n\n)
      assert :ok = GenServer.call(server, {:http_event, {:data, sse_data}})

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.type == :content
      assert chunk.text == "Hello"

      StreamServer.cancel(server)
    end

    test "handles SSE events across chunk boundaries" do
      server = start_server([])
      _task = mock_http_task(server)

      chunk1 = ~s(data: {"choices": [{"delta": {"content": "Hel)
      chunk2 = ~s(lo World"}}]}\n\n)

      assert :ok = GenServer.call(server, {:http_event, {:data, chunk1}})
      assert :ok = GenServer.call(server, {:http_event, {:data, chunk2}})

      assert {:ok, chunk} = StreamServer.next(server, 200)
      assert chunk.type == :content
      assert chunk.text == "Hello World"

      StreamServer.cancel(server)
    end

    test "detects completion via [DONE] signal" do
      server = start_server([])
      _task = mock_http_task(server)

      sse_content = ~s(data: {"choices": [{"delta": {"content": "Hello"}}]}\n\n)
      sse_done = ~s(data: [DONE]\n\n)

      assert :ok = GenServer.call(server, {:http_event, {:data, sse_content}})
      assert :ok = GenServer.call(server, {:http_event, {:data, sse_done}})

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.text == "Hello"

      assert :halt = StreamServer.next(server, 100)

      StreamServer.cancel(server)
    end

    test "handles completion via :done event" do
      server = start_server([])
      _task = mock_http_task(server)

      sse_content = ~s(data: {"choices": [{"delta": {"content": "Test"}}]}\n\n)
      assert :ok = GenServer.call(server, {:http_event, {:data, sse_content}})

      assert :ok = GenServer.call(server, {:http_event, :done})

      assert {:ok, chunk} = StreamServer.next(server, 100)
      assert chunk.text == "Test"

      assert :halt = StreamServer.next(server, 100)

      StreamServer.cancel(server)
    end

    test "processes error events" do
      server = start_server([])
      _task = mock_http_task(server)

      error_reason = {:request_failed, "Connection timeout"}
      assert :ok = GenServer.call(server, {:http_event, {:error, error_reason}})

      assert {:error, ^error_reason} = StreamServer.next(server, 100)

      StreamServer.cancel(server)
    end
  end

  describe "token queuing and consumer interface" do
    test "queues multiple tokens from single SSE event" do
      server = start_server()
      _task = mock_http_task(server)

      sse_data = """
      data: {"choices": [{"delta": {"content": "Hello"}}]}

      data: {"choices": [{"delta": {"content": " World"}}]}

      """

      assert :ok = GenServer.call(server, {:http_event, {:data, sse_data}})

      assert {:ok, chunk1} = StreamServer.next(server, 100)
      assert chunk1.text == "Hello"

      assert {:ok, chunk2} = StreamServer.next(server, 100)
      assert chunk2.text == " World"

      StreamServer.cancel(server)
    end

    test "handles empty queue when stream is still active" do
      server = start_server()
      _task = mock_http_task(server)

      consume_task =
        Task.async(fn ->
          StreamServer.next(server, 200)
        end)

      assert :ok = await_waiting_callers(server, [:next])
      sse_data = ~s(data: {"choices": [{"delta": {"content": "Delayed"}}]}\n\n)
      assert :ok = GenServer.call(server, {:http_event, {:data, sse_data}})

      assert {:ok, chunk} = Task.await(consume_task)
      assert chunk.text == "Delayed"

      StreamServer.cancel(server)
    end

    test "handles concurrent consumers" do
      server = start_server()
      _task = mock_http_task(server)

      for i <- 1..5 do
        sse_data = ~s(data: {"choices": [{"delta": {"content": "#{i}"}}]}\n\n)
        assert :ok = GenServer.call(server, {:http_event, {:data, sse_data}})
      end

      consumers =
        for _ <- 1..3 do
          Task.async(fn ->
            case StreamServer.next(server, 100) do
              {:ok, chunk} -> chunk.text
              _ -> nil
            end
          end)
        end

      assert Enum.sort(Task.await_many(consumers)) == ["1", "2", "3"]
      assert {:ok, %{text: "4"}} = StreamServer.next(server, 100)
      assert {:ok, %{text: "5"}} = StreamServer.next(server, 100)

      StreamServer.cancel(server)
    end
  end
end

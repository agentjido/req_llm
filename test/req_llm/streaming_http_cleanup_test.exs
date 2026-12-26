defmodule ReqLLM.StreamingHTTPCleanupTest do
  @moduledoc """
  Characterizes producer, connection and Finch pool cleanup for a real HTTP/SSE
  stream served by a local Bandit endpoint.

  The stream request is redirected to the local endpoint with the per-request
  `on_finch_request` callback. No provider is contacted.
  """
  use ExUnit.Case, async: false

  alias ReqLLM.{Context, Streaming, StreamResponse}
  alias ReqLLM.StreamResponse.MetadataHandle

  @moduletag :capture_log
  @model %{provider: :openai, id: "gpt-4-turbo"}

  defmodule Endpoint do
    @behaviour Plug

    @chunk ~s(data: {"id":"chatcmpl-1","choices":[{"delta":{"content":"Hello"}}]}\n\n)
    @done "data: [DONE]\n\n"

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      owner = Keyword.fetch!(opts, :owner)
      send(owner, {:sse_request, self()})

      case Keyword.fetch!(opts, :mode) do
        :hold ->
          conn |> start() |> write(@chunk) |> hold(owner)

        :silent ->
          conn |> start() |> write(@chunk) |> wait_for_close(owner)

        :finish ->
          conn |> start() |> write(@chunk) |> write(@done)

        :drop ->
          conn |> start() |> write(@chunk) |> drop(owner)

        :http_500 ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(500, ~s({"error":{"message":"boom"}}))
      end
    end

    defp start(conn) do
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)
    end

    defp write(conn, data) do
      {:ok, conn} = Plug.Conn.chunk(conn, data)
      conn
    end

    defp hold(conn, owner) do
      Process.sleep(10)

      case Plug.Conn.chunk(conn, ": keep-alive\n\n") do
        {:ok, conn} ->
          hold(conn, owner)

        {:error, reason} ->
          send(owner, {:sse_closed, self(), reason})
          conn
      end
    end

    defp wait_for_close(conn, owner) do
      Process.sleep(1_000)

      case Plug.Conn.chunk(conn, ": keep-alive\n\n") do
        {:ok, conn} ->
          wait_for_close(conn, owner)

        {:error, reason} ->
          send(owner, {:sse_closed, self(), reason})
          conn
      end
    end

    defp drop(conn, owner) do
      send(owner, {:sse_dropping, self()})
      Process.sleep(20)
      Process.exit(self(), :kill)
      conn
    end
  end

  defp start_endpoint(mode) do
    server =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, owner: self(), mode: mode},
         port: 0,
         ip: {127, 0, 0, 1},
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)
    port
  end

  defp open_stream(port, opts) do
    redirect = fn request -> %{request | scheme: :http, host: "127.0.0.1", port: port} end
    {:ok, model} = ReqLLM.model(@model)

    {:ok, response} =
      Streaming.start_stream(
        ReqLLM.Providers.OpenAI,
        model,
        Context.new([Context.user("hi")]),
        Keyword.merge(
          [
            api_key: "test-key",
            on_finch_request: redirect,
            max_retries: 0,
            receive_timeout: 5_000
          ],
          opts
        )
      )

    response
  end

  defp start_stream(mode, opts \\ [], open \\ &open_stream/2) do
    port = start_endpoint(mode)
    servers = live(ReqLLM.StreamServer)
    handles = live(MetadataHandle)
    response = open.(port, opts)
    on_exit(fn -> StreamResponse.close(response) end)

    assert_receive {:sse_request, handler}, 5_000
    [server] = MapSet.to_list(MapSet.difference(live(ReqLLM.StreamServer), servers))
    assert [handle] = MapSet.to_list(MapSet.difference(live(MetadataHandle), handles))
    assert handle == response.metadata_handle

    %{
      response: response,
      port: port,
      handler: handler,
      server: server,
      producer: :sys.get_state(server).http_task,
      handle: handle,
      checked_out: pool_checked_out(port)
    }
  end

  defp live(module) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        Keyword.get(dictionary, :"$initial_call") == {module, :init, 1},
        into: MapSet.new(),
        do: pid
  end

  defp pool_checked_out(port) do
    {:ok, pool} = Finch.find_pool(ReqLLM.Finch, Finch.Pool.new("http://127.0.0.1:#{port}"))
    map_size(:sys.get_state(pool).monitors)
  end

  defp wait_until(fun, attempts \\ 300)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end

  defp consume(%StreamResponse{stream: stream}) do
    owner = self()

    try do
      stream |> Stream.each(&send(owner, {:chunk, &1})) |> Stream.run()
      :ok
    rescue
      error -> {:error, error}
    after
      send(owner, :consume_done)
    end
  end

  defp delivered_text do
    receive do
      :consume_done -> []
      {:chunk, %{type: :content, text: text}} -> [text | delivered_text()]
      {:chunk, _other} -> delivered_text()
    after
      1_000 -> flunk("consumer did not finish")
    end
  end

  defp assert_producer_and_server_released(ctx) do
    assert wait_until(fn -> not Process.alive?(ctx.server) end),
           "#{ctx[:row]} StreamServer still alive"

    assert wait_until(fn -> not Process.alive?(ctx.producer) end),
           "#{ctx[:row]} HTTP producer still alive"

    assert wait_until(fn ->
             ctx.producer not in Task.Supervisor.children(ReqLLM.TaskSupervisor)
           end),
           "#{ctx[:row]} HTTP producer still supervised"
  end

  defp assert_handle_stays_until_closed(ctx) do
    assert Process.alive?(ctx.handle)
    StreamResponse.close(ctx.response)
    assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
  end

  defp assert_connection_released(ctx) do
    assert wait_until(fn -> pool_checked_out(ctx.port) == 0 end),
           "#{ctx[:row]} pool connection still checked out"
  end

  defp assert_endpoint_saw_close(ctx) do
    assert_receive {:sse_closed, handler, :closed},
                   5_000,
                   "#{ctx[:row]} endpoint did not see the close"

    assert handler == ctx.handler, "#{ctx[:row]} close reported by another handler"

    assert wait_until(fn -> not Process.alive?(ctx.handler) end),
           "#{ctx[:row]} endpoint handler still alive"
  end

  defp assert_fully_released(ctx) do
    assert_producer_and_server_released(ctx)
    assert_connection_released(ctx)

    assert wait_until(fn -> not Process.alive?(ctx.handle) end),
           "#{ctx[:row]} metadata handle still alive"
  end

  describe "a consumer that stops or cancels while the endpoint is still sending" do
    test "an early halt closes the producer, server, handle and connection" do
      ctx = start_stream(:hold)
      assert ctx.checked_out == 1

      assert [%{text: "Hello"}] = Enum.take(ctx.response.stream, 1)

      assert_fully_released(ctx)
      assert_endpoint_saw_close(ctx)
    end

    test "StreamResponse.close or the cancel function before any read releases everything" do
      close = &StreamResponse.close/1
      cancel = fn response -> response.cancel.() end

      for {row, closer, repeats} <- [
            {"StreamResponse.close/1", close, [close, cancel]},
            {"cancel function", cancel, []}
          ] do
        ctx = Map.put(start_stream(:hold), :row, row)

        assert closer.(ctx.response) == :ok, "#{row}: first call did not return :ok"
        assert_fully_released(ctx)
        assert_endpoint_saw_close(ctx)

        for repeat <- repeats do
          assert repeat.(ctx.response) == :ok, "#{row}: repeated call did not return :ok"
        end
      end
    end

    test "a consumer killed inside its first chunk callback releases the transport but not the handle" do
      ctx = start_stream(:hold)
      parent = self()

      consumer =
        spawn(fn ->
          Enum.each(ctx.response.stream, fn _chunk ->
            send(parent, {:in_first_chunk, self()})
            Process.sleep(:infinity)
          end)
        end)

      on_exit(fn -> Process.exit(consumer, :kill) end)
      ref = Process.monitor(consumer)

      assert_receive {:in_first_chunk, ^consumer}, 5_000
      assert Process.alive?(ctx.server)
      assert Process.alive?(ctx.producer)
      assert pool_checked_out(ctx.port) == 1
      refute_received {:sse_closed, _handler, _reason}

      Process.exit(consumer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^consumer, :killed}, 5_000

      assert_producer_and_server_released(ctx)
      assert_connection_released(ctx)
      assert_endpoint_saw_close(ctx)
      assert_handle_stays_until_closed(ctx)
    end

    test "a callback that raises in process_stream releases everything" do
      ctx = start_stream(:hold)

      assert {:error, %RuntimeError{message: "consumer failed"}} =
               StreamResponse.process_stream(ctx.response,
                 on_chunk: fn _chunk -> raise "consumer failed" end
               )

      assert_fully_released(ctx)
      assert_endpoint_saw_close(ctx)
    end

    test "an owner killed without reading takes the server, producer, handle and connection with it" do
      {ctx, owner, ref} = start_owned_stream(:hold)

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 5_000

      assert_producer_and_server_released(ctx)
      assert_connection_released(ctx)
      assert_endpoint_saw_close(ctx)
      assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
    end

    test "an owner that returns normally without reading releases the transport but not the handle" do
      {ctx, owner, ref} = start_owned_stream(:hold)

      send(owner, :exit_now)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 5_000

      assert_producer_and_server_released(ctx)
      assert_connection_released(ctx)
      assert_endpoint_saw_close(ctx)
      assert_handle_stays_until_closed(ctx)
    end

    test "an abandoned stream with a live owner is not released until it is closed" do
      ctx = start_stream(:hold)

      Process.sleep(300)

      assert Process.alive?(ctx.server)
      assert Process.alive?(ctx.producer)
      assert Process.alive?(ctx.handle)
      assert pool_checked_out(ctx.port) == 1
      refute_received {:sse_closed, _handler, _reason}

      StreamResponse.close(ctx.response)
      assert_fully_released(ctx)
      assert_endpoint_saw_close(ctx)
    end
  end

  describe "a stream that ends with a terminal error or deadline" do
    test "an HTTP 500 raises the provider error and releases the server and connection" do
      ctx = start_stream(:http_500)

      assert {:error, %ReqLLM.Error.API.Stream{cause: %ReqLLM.Error.API.Request{} = cause}} =
               consume(ctx.response)

      assert cause.reason == "boom"
      assert delivered_text() == []
      assert_terminal_state_released(ctx)
    end

    test "a connection dropped after output delivers the text, then a transport error" do
      ctx = start_stream(:drop)

      assert {:error, %ReqLLM.Error.API.Stream{cause: %Finch.TransportError{reason: :closed}}} =
               consume(ctx.response)

      assert delivered_text() == ["Hello"]
      assert_terminal_state_released(ctx)
    end

    test "total_timeout raises a total timeout and closes the connection" do
      ctx = start_stream(:hold, total_timeout: 500)

      assert {:error, %ReqLLM.Error.API.Stream{cause: %ReqLLM.Error.API.Timeout{kind: :total}}} =
               consume(ctx.response)

      assert delivered_text() == ["Hello"]
      assert_terminal_state_released(ctx)
      assert_endpoint_saw_close(ctx)
    end

    test "stream_idle_timeout raises an idle timeout and closes the connection" do
      ctx = start_stream(:hold, stream_idle_timeout: 500)

      assert {:error,
              %ReqLLM.Error.API.Stream{cause: %ReqLLM.Error.API.Timeout{kind: :stream_idle}}} =
               consume(ctx.response)

      assert delivered_text() == ["Hello"]
      assert_terminal_state_released(ctx)
      assert_endpoint_saw_close(ctx)
    end

    test "a transport receive timeout raises a transport error and closes the connection" do
      ctx = start_stream(:silent, receive_timeout: 500, stream_idle_timeout: 10_000)

      assert {:error, %ReqLLM.Error.API.Stream{cause: %Finch.TransportError{reason: :timeout}}} =
               consume(ctx.response)

      assert delivered_text() == ["Hello"]
      assert_terminal_state_released(ctx)
      assert_endpoint_saw_close(ctx)
    end

    test "a stream that completes normally releases the server and connection" do
      ctx = start_stream(:finish)

      assert :ok = consume(ctx.response)
      assert delivered_text() == ["Hello"]
      assert_terminal_state_released(ctx)
    end
  end

  defp assert_terminal_state_released(ctx) do
    assert_producer_and_server_released(ctx)
    assert_connection_released(ctx)
    assert_handle_stays_until_closed(ctx)
  end

  defp start_owned_stream(mode) do
    parent = self()

    open = fn port, opts ->
      owner =
        spawn(fn ->
          send(parent, {:owner_started, self(), open_stream(port, opts)})

          receive do
            :exit_now -> :ok
          end
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      send(parent, {:owner, owner, Process.monitor(owner)})
      assert_receive {:owner_started, ^owner, response}, 5_000
      response
    end

    ctx = start_stream(mode, [], open)
    assert_receive {:owner, owner, ref}
    {ctx, owner, ref}
  end
end

defmodule ReqLLM.StreamingWebSocketCleanupTest do
  @moduledoc """
  Characterizes producer, session and socket cleanup for an OpenAI Responses
  WebSocket stream served by a local Bandit endpoint.

  The endpoint sends one text delta for each `response.create` frame and then
  holds the socket open until the test tells it to finish. No provider is
  contacted.

  Whether a stream is stopped or completes, in either order of producer and
  consumer, the owned session's WebSockex client exits and the endpoint sees
  the socket close. The consumer-first completion test holds the session's
  close call so the consumer reads the terminal chunk and metadata first.
  """
  use ExUnit.Case, async: false

  alias ReqLLM.Streaming.WebSocketSession
  alias ReqLLM.{StreamResponse, StreamServer}
  alias ReqLLM.StreamResponse.MetadataHandle

  @moduletag :capture_log

  defmodule Endpoint do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, owner), do: WebSockAdapter.upgrade(conn, __MODULE__.Socket, owner, [])

    defmodule Socket do
      @behaviour WebSock

      @impl true
      def init(owner) do
        send(owner, {:ws_connected, self()})
        {:ok, owner}
      end

      @impl true
      def handle_in({message, _opts}, owner) do
        send(owner, {:ws_frame, self(), Jason.decode!(message)})
        delta = %{"type" => "response.output_text.delta", "delta" => "Hello"}
        {:push, {:text, Jason.encode!(delta)}, owner}
      end

      @impl true
      def handle_info(:finish, owner) do
        completed = %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_cleanup",
            "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
          }
        }

        {:push, {:text, Jason.encode!(completed)}, owner}
      end

      def handle_info(_message, owner), do: {:ok, owner}

      @impl true
      def terminate(reason, owner) do
        send(owner, {:ws_closed, self(), reason})
        :ok
      end
    end
  end

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, self()},
         port: 0,
         ip: {127, 0, 0, 1},
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {:ok, base_url: "http://127.0.0.1:#{port}/v1"}
  end

  describe "a consumer that stops or cancels while the endpoint is still sending" do
    test "an early halt closes the producer, server, owned session, connection and handle", %{
      base_url: base_url
    } do
      ctx = start_stream(base_url)

      assert [%{text: "Hello"}] = Enum.take(ctx.response.stream, 1)

      assert_fully_released(ctx)
    end

    test "StreamResponse.close before any read closes everything and is idempotent", %{
      base_url: base_url
    } do
      ctx = start_stream(base_url)

      assert :ok = StreamResponse.close(ctx.response)
      assert_fully_released(ctx)

      assert :ok = StreamResponse.close(ctx.response)
      assert :ok = ctx.response.cancel.()
    end

    test "the cancel function alone releases the producer, server, owned session and connection",
         %{
           base_url: base_url
         } do
      ctx = start_stream(base_url)

      assert :ok = ctx.response.cancel.()
      assert_fully_released(ctx)
    end

    test "a consumer killed inside its first chunk callback releases the transport but not the handle",
         %{base_url: base_url} do
      ctx = start_stream(base_url)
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
      assert Process.alive?(ctx.session)
      refute_received {:ws_closed, _socket, _reason}

      Process.exit(consumer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^consumer, :killed}, 5_000

      assert_transport_released(ctx)
      assert_handle_stays_until_closed(ctx)
      assert_connection_closed(ctx)
    end

    test "an owner killed without reading takes the server, producer, owned session, connection and handle with it",
         %{base_url: base_url} do
      {ctx, owner, ref} = start_owned_stream(base_url)

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 5_000

      assert_fully_released(ctx)
    end

    test "an owner that returns normally without reading releases the transport but not the handle",
         %{base_url: base_url} do
      {ctx, owner, ref} = start_owned_stream(base_url)

      send(owner, :exit_now)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}, 5_000

      assert_transport_released(ctx)
      assert_handle_stays_until_closed(ctx)
      assert_connection_closed(ctx)
    end

    test "an abandoned stream with a live owner is not released until it is closed", %{
      base_url: base_url
    } do
      ctx = start_stream(base_url)

      :sys.get_state(ctx.server)
      assert Process.alive?(ctx.server)
      assert Process.alive?(ctx.producer)
      assert Process.alive?(ctx.session)
      assert Process.alive?(ctx.handle)
      refute_received {:ws_closed, _socket, _reason}

      assert :ok = StreamResponse.close(ctx.response)
      assert_fully_released(ctx)
    end
  end

  describe "a stream that finishes or uses a caller-owned session" do
    test "a completed stream whose producer finishes first closes the owned session and socket before the consumer reads",
         %{base_url: base_url} do
      ctx = start_stream(base_url)
      socket = ctx.socket

      send(socket, :finish)

      assert_receive {:ws_closed, ^socket, _reason}, 5_000
      assert wait_until(fn -> not Process.alive?(ctx.client) end), "WebSocket client still alive"

      assert StreamResponse.text(ctx.response) == "Hello"
      assert StreamResponse.finish_reason(ctx.response) == :stop
      assert_transport_released(ctx)
    end

    test "a completed stream whose consumer reads the terminal first still closes the owned connection",
         %{base_url: base_url} do
      ctx = start_stream(base_url)
      socket = ctx.socket
      hold_close(ctx.session)
      session_ref = Process.monitor(ctx.session)

      send(socket, :finish)

      assert StreamResponse.text(ctx.response) == "Hello"
      assert StreamResponse.finish_reason(ctx.response) == :stop

      assert_receive {:DOWN, ^session_ref, :process, _session, reason}, 5_000
      refute reason == :normal

      assert_transport_released(ctx)
      assert_connection_closed(ctx)
    end

    test "cancelling a stream on a caller-owned session leaves the session and socket open", %{
      base_url: base_url
    } do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      {:ok, session} =
        ReqLLM.Providers.OpenAI.WebSocket.start_responses_session(model,
          base_url: base_url,
          api_key: "test-key"
        )

      on_exit(fn -> close_session(session) end)
      assert_receive {:ws_connected, socket}, 5_000

      ctx = start_stream(base_url, openai_websocket_session: session)
      assert ctx.session == nil
      assert ctx.socket == socket

      assert [%{text: "Hello"}] = Enum.take(ctx.response.stream, 1)

      assert_producer_and_server_released(ctx)
      assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
      reused = start_stream(base_url, openai_websocket_session: session)
      assert reused.socket == socket
      assert [%{text: "Hello"}] = Enum.take(reused.response.stream, 1)
      refute_received {:ws_closed, ^socket, _reason}

      close_session(session)
      assert_receive {:ws_closed, ^socket, _reason}, 5_000
    end
  end

  defp open_stream(base_url, provider_options) do
    {:ok, response} =
      ReqLLM.stream_text("openai:gpt-5", "hi",
        base_url: base_url,
        api_key: "test-key",
        receive_timeout: 5_000,
        provider_options: Keyword.merge([openai_stream_transport: :websocket], provider_options)
      )

    response
  end

  defp start_stream(base_url, provider_options \\ [], open \\ &open_stream/2) do
    servers = live(StreamServer)
    sessions = live(WebSocketSession)
    handles = live(MetadataHandle)
    response = open.(base_url, provider_options)
    on_exit(fn -> StreamResponse.close(response) end)

    socket =
      if Keyword.has_key?(provider_options, :openai_websocket_session) do
        assert_receive {:ws_frame, socket, %{"type" => "response.create"}}, 5_000
        socket
      else
        assert_receive {:ws_connected, socket}, 5_000
        assert_receive {:ws_frame, ^socket, %{"type" => "response.create"}}, 5_000
        socket
      end

    assert [server] = MapSet.to_list(MapSet.difference(live(StreamServer), servers))
    assert [handle] = MapSet.to_list(MapSet.difference(live(MetadataHandle), handles))
    assert handle == response.metadata_handle

    session =
      case MapSet.to_list(MapSet.difference(live(WebSocketSession), sessions)) do
        [session] -> session
        [] -> nil
      end

    client = if session, do: :sys.get_state(session).client_pid

    %{
      response: response,
      server: server,
      producer: :sys.get_state(server).http_task,
      session: session,
      client: client,
      socket: socket,
      handle: handle
    }
  end

  defp start_owned_stream(base_url) do
    parent = self()

    open = fn url, provider_options ->
      owner =
        spawn(fn ->
          send(parent, {:owner_started, self(), open_stream(url, provider_options)})

          receive do
            :exit_now -> :ok
          end
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      send(parent, {:owner, owner, Process.monitor(owner)})
      assert_receive {:owner_started, ^owner, response}, 5_000
      response
    end

    ctx = start_stream(base_url, [], open)
    assert_receive {:owner, owner, ref}
    {ctx, owner, ref}
  end

  defp live(module) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        Keyword.get(dictionary, :"$initial_call") == {module, :init, 1},
        into: MapSet.new(),
        do: pid
  end

  defp assert_connection_closed(ctx) do
    assert wait_until(fn -> not Process.alive?(ctx.client) end), "WebSocket client still alive"
    socket = ctx.socket
    assert_receive {:ws_closed, ^socket, _reason}, 5_000
  end

  defp hold_close(session) do
    hold = fn
      state, {:in, {:"$gen_call", _from, :close}}, _process_state ->
        receive do
          :release_close -> state
        end

      state, _event, _process_state ->
        state
    end

    :ok = :sys.install(session, {hold, :held})
    on_exit(fn -> if Process.alive?(session), do: send(session, :release_close) end)
  end

  defp close_session(session) do
    WebSocketSession.close(session)
  catch
    :exit, _reason -> :ok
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

  defp assert_producer_and_server_released(ctx) do
    assert wait_until(fn -> not Process.alive?(ctx.server) end), "StreamServer still alive"

    assert wait_until(fn -> not Process.alive?(ctx.producer) end),
           "WebSocket producer still alive"

    assert wait_until(fn ->
             ctx.producer not in Task.Supervisor.children(ReqLLM.TaskSupervisor)
           end)
  end

  defp assert_transport_released(ctx) do
    assert_producer_and_server_released(ctx)
    assert wait_until(fn -> not Process.alive?(ctx.session) end), "WebSocket session still alive"
  end

  defp assert_fully_released(ctx) do
    assert_transport_released(ctx)
    assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
    assert_connection_closed(ctx)
  end

  defp assert_handle_stays_until_closed(ctx) do
    assert Process.alive?(ctx.handle)
    StreamResponse.close(ctx.response)
    assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
  end
end

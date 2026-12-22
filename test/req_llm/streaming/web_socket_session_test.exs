defmodule ReqLLM.Streaming.WebSocketSessionTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Streaming.WebSocketSession

  defmodule Endpoint do
    @behaviour Plug

    @impl Plug
    def init(owner), do: owner

    @impl Plug
    def call(%Plug.Conn{request_path: "/gated"} = conn, owner) do
      send(owner, {:upgrade_pending, self()})

      receive do
        :upgrade -> WebSockAdapter.upgrade(conn, __MODULE__.Socket, owner, [])
      after
        5_000 -> Plug.Conn.send_resp(conn, 504, "")
      end
    end

    def call(conn, owner), do: WebSockAdapter.upgrade(conn, __MODULE__.Socket, owner, [])

    defmodule Socket do
      @behaviour WebSock

      @impl true
      def init(owner), do: {:ok, owner}

      @impl true
      def handle_in({"binary", _opts}, owner), do: {:push, {:binary, <<1, 2, 3>>}, owner}
      def handle_in({"close", _opts}, owner), do: {:stop, :normal, owner}
      def handle_in({"fail", _opts}, owner), do: {:stop, :normal, {1011, "server error"}, owner}
      def handle_in({"drop", _opts}, _owner), do: Process.exit(self(), :kill)

      def handle_in({message, _opts}, owner) do
        send(owner, {:server_received, message})
        {:push, {:text, "echo:" <> message}, owner}
      end

      @impl true
      def handle_info(_message, owner), do: {:ok, owner}
    end
  end

  setup do
    server =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, self()},
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {:ok, base_url: "ws://127.0.0.1:#{port}"}
  end

  defp open(url, opts \\ []) do
    {:ok, session} = WebSocketSession.start_link(url, opts)
    on_exit(fn -> if Process.alive?(session), do: WebSocketSession.close(session) end)
    assert :ok = WebSocketSession.await_connected(session, 2_000)
    session
  end

  test "refuses to send before the connection opens, then sends queued initial messages", %{
    base_url: base_url
  } do
    {:ok, session} = WebSocketSession.start_link(base_url <> "/gated", initial_messages: ["hi"])
    assert_receive {:upgrade_pending, upgrade_pid}, 2_000

    assert {:error, :not_connected} = WebSocketSession.send_text(session, "too early")

    send(upgrade_pid, :upgrade)

    assert :ok = WebSocketSession.await_connected(session)
    assert_receive {:server_received, "hi"}, 2_000
    refute_received {:server_received, "too early"}
    assert {:ok, "echo:hi"} = WebSocketSession.next_message(session)
    assert :ok = WebSocketSession.close(session)
  end

  test "delivers binary frames in order with text frames", %{base_url: base_url} do
    session = open(base_url <> "/socket")

    assert :ok = WebSocketSession.send_text(session, "binary")
    assert :ok = WebSocketSession.send_json(session, %{"n" => 1})

    assert {:ok, <<1, 2, 3>>} = WebSocketSession.next_message(session, 2_000)
    assert {:ok, ~s(echo:{"n":1})} = WebSocketSession.next_message(session, 2_000)
  end

  test "a normal server close halts readers and rejects further use", %{base_url: base_url} do
    session = open(base_url <> "/socket")

    reader = Task.async(fn -> WebSocketSession.next_message(session, 2_000) end)
    assert :ok = WebSocketSession.send_text(session, "close")

    assert :halt = Task.await(reader)
    assert :halt = WebSocketSession.next_message(session, 0)
    assert {:error, :closed} = WebSocketSession.await_connected(session, 0)
    assert {:error, :closed} = WebSocketSession.send_text(session, "after close")
  end

  test "an abrupt disconnect without a close frame is treated as closed", %{base_url: base_url} do
    session = open(base_url <> "/socket")

    reader = Task.async(fn -> WebSocketSession.next_message(session, 2_000) end)
    assert :ok = WebSocketSession.send_text(session, "drop")

    assert :halt = Task.await(reader)
  end

  test "a server error close code is reported to readers, senders and connect waiters", %{
    base_url: base_url
  } do
    session = open(base_url <> "/socket")

    reader = Task.async(fn -> WebSocketSession.next_message(session, 2_000) end)
    assert :ok = WebSocketSession.send_text(session, "fail")

    assert {:error, {:remote, 1011, "server error"} = reason} = Task.await(reader)
    assert {:error, ^reason} = WebSocketSession.next_message(session, 0)
    assert {:error, ^reason} = WebSocketSession.send_text(session, "after failure")
    assert {:error, ^reason} = WebSocketSession.await_connected(session, 0)
  end

  test "ignores unrelated messages", %{base_url: base_url} do
    session = open(base_url <> "/socket")

    send(session, {:unrelated, :message})

    assert :ok = WebSocketSession.send_text(session, "still open")
    assert {:ok, "echo:still open"} = WebSocketSession.next_message(session, 2_000)
  end

  test "fails to start for a URL without a scheme" do
    Process.flag(:trap_exit, true)

    assert {:error, %WebSockex.URLError{}} = WebSocketSession.start_link("//example.invalid/ws")
  end
end

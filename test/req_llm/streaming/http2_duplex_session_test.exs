defmodule ReqLLM.Streaming.HTTP2DuplexSessionTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Streaming.HTTP2DuplexSession, as: Session
  alias ReqLLM.Test.LoopbackTLS

  defmodule Peer do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(owner), do: owner

    @impl true
    def call(conn, owner) do
      send(
        owner,
        {:opened, get_http_protocol(conn), conn.method, conn.host, conn.request_path,
         conn.query_string, get_req_header(conn, "x-test")}
      )

      {:more, first, conn} = read_body(conn, length: 1)
      conn = conn |> put_resp_header("x-stream", "duplex") |> send_chunked(200)
      {:ok, conn} = chunk(conn, "echo:" <> first)
      {:ok, rest, conn} = read_body(conn)
      send(owner, {:input_complete, rest})
      {:ok, conn} = chunk(conn, "end")
      conn
    end
  end

  setup_all do
    {server, cas} = LoopbackTLS.options(~c"localhost")
    previous = :public_key.cacerts_get()
    path = LoopbackTLS.write_cacertfile(cas)

    on_exit(fn ->
      :public_key.cacerts_clear()
      assert :public_key.cacerts_get() == previous
    end)

    :ok = :public_key.cacerts_load(path)
    {:ok, server_tls: server}
  end

  defp listen(tls) do
    server =
      start_supervised!(
        {Bandit,
         plug: {Peer, self()},
         scheme: :https,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [transport_options: tls]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    "https://localhost:#{port}"
  end

  test "exchanges data in both directions before the request ends", %{server_tls: tls} do
    url = listen(tls) <> "/stream?model=local"
    headers = [{"Host", "wrong.invalid"}, {"x-test", "sent"}]
    assert {:ok, session} = Session.start_link("post", url, headers, self())
    assert :ok = Session.await_connected(session)
    assert Session.info(session) == %{status: :open, http_status: nil, resp_headers: []}

    assert_receive {:opened, :"HTTP/2", "POST", "localhost", "/stream", "model=local", ["sent"]},
                   2_000

    assert :ok = Session.send_data(session, "hello")
    assert {:data, "echo:hello"} = next_event(session)
    assert %{status: :open, http_status: 200, resp_headers: headers} = Session.info(session)
    assert {"x-stream", "duplex"} in headers

    body = :binary.copy(<<0, 127, 255>>, 50_000)
    assert :ok = Session.send_data(session, body)
    assert :ok = Session.done_sending(session)
    assert_receive {:input_complete, ^body}, 2_000
    assert {:data, "end"} = next_event(session)
    assert {:data, <<>>} = next_event(session)
    assert {:done, 200, ^headers} = next_event(session)
    assert Session.info(session) == %{status: :closed, http_status: 200, resp_headers: headers}
    assert {:error, :closed} = Session.await_connected(session)
    assert {:error, :closed} = Session.send_data(session, "too late")
    assert :ok = Session.done_sending(session)
    close_session(session)
  end

  test "repeated end of input delivers one body and one terminal notification", %{server_tls: tls} do
    assert {:ok, session} = Session.start_link("POST", listen(tls), [], self())
    assert_receive {:opened, :"HTTP/2", "POST", "localhost", "/", "", []}, 2_000
    assert :ok = Session.send_data(session, "first")
    assert {:data, "echo:first"} = next_event(session)
    assert :ok = Session.send_data(session, "last")
    assert :ok = Session.done_sending(session)
    assert :ok = Session.done_sending(session)
    assert_receive {:input_complete, "last"}, 2_000
    assert {:data, "end"} = next_event(session)
    assert {:data, <<>>} = next_event(session)
    assert {:done, 200, _headers} = next_event(session)
    close_session(session)
    refute_received {:input_complete, _}
  end

  test "a peer disconnect reports one error to the owner and rejects further writes", %{
    server_tls: tls
  } do
    {url, peer} = tls_peer(tls)
    assert {:ok, session} = Session.start_link("POST", url, [], self())
    socket = Task.await(peer)
    :ok = :ssl.close(socket)

    assert {:error, %Mint.TransportError{} = reason} = next_event(session)
    assert %{status: {:error, ^reason}} = Session.info(session)
    assert {:error, ^reason} = Session.send_data(session, "later")
    assert {:error, ^reason} = Session.done_sending(session)
    close_session(session)
  end

  test "shutdown of the linked owner releases the session and the peer socket", %{server_tls: tls} do
    {url, peer} = tls_peer(tls)
    parent = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        {:ok, session} = Session.start_link("POST", url, [], self())
        send(parent, {:session, session})

        receive do
          :shutdown -> exit(:shutdown)
        end
      end)

    on_exit(fn -> Process.exit(owner, :kill) end)
    assert_receive {:session, session}, 2_000
    ref = Process.monitor(session)
    socket = Task.await(peer)
    :ok = :ssl.setopts(socket, active: true)
    send(owner, :shutdown)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :shutdown}, 2_000
    assert_receive {:DOWN, ^ref, :process, ^session, :shutdown}, 2_000
    assert_receive {:ssl_closed, ^socket}, 2_000
  end

  test "a failed TLS handshake returns an error before opening a stream" do
    Process.flag(:trap_exit, true)
    {other_server, _other_cas} = LoopbackTLS.options(~c"localhost")
    url = listen(other_server)

    assert {:error, %Mint.TransportError{reason: {:tls_alert, _}}} =
             Session.start_link("POST", url, [], self())

    refute_received {:opened, _, _, _, _, _, _}
    refute_received {:http2_duplex, _, _}
  end

  defp next_event(session) do
    assert_receive {:http2_duplex, ^session, event}, 2_000
    event
  end

  defp close_session(session) do
    ref = Process.monitor(session)
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^ref, :process, ^session, :normal}, 2_000
    refute_received {:http2_duplex, ^session, _}
  end

  defp tls_peer(tls) do
    opts = [ip: {127, 0, 0, 1}, active: false, mode: :binary, alpn_preferred_protocols: ["h2"]]
    {:ok, listener} = :ssl.listen(0, opts ++ tls)
    {:ok, {_, port}} = :ssl.sockname(listener)
    owner = self()

    peer =
      Task.async(fn ->
        {:ok, raw} = :ssl.transport_accept(listener, 2_000)
        {:ok, socket} = :ssl.handshake(raw, 2_000)
        :ok = :ssl.close(listener)
        assert {:ok, "h2"} = :ssl.negotiated_protocol(socket)
        assert {:ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} = :ssl.recv(socket, 24, 2_000)
        :ok = :ssl.controlling_process(socket, owner)
        socket
      end)

    {"https://localhost:#{port}/stream", peer}
  end
end

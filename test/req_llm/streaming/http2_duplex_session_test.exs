defmodule ReqLLM.Streaming.HTTP2DuplexSessionTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.Streaming.HTTP2DuplexSession, as: Session

  defmodule Router do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    post "/echo" do
      notify(
        {:request, conn.method, conn.host, conn.request_path, conn.query_string,
         Map.new(conn.req_headers)}
      )

      conn
      |> put_resp_header("x-echo", "yes")
      |> send_chunked(200)
      |> echo()
    end

    post "/reject" do
      {:ok, body, conn} = read_body(conn)
      notify({:rejected_body, body})
      send_resp(conn, 422, "rejected")
    end

    defp echo(conn) do
      case read_body(conn, length: 1, read_timeout: 5_000) do
        {:more, data, conn} ->
          {:ok, conn} = chunk(conn, data)
          echo(conn)

        {:ok, "", conn} ->
          conn

        {:ok, data, conn} ->
          {:ok, conn} = chunk(conn, data)
          conn
      end
    end

    defp notify(message) do
      send(Application.fetch_env!(:req_llm, :http2_duplex_session_test_pid), message)
    end
  end

  setup do
    Process.flag(:trap_exit, true)
    Application.put_env(:req_llm, :http2_duplex_session_test_pid, self())

    {server_tls_options, cacerts} = tls_options()
    cacertfile = write_cacertfile(cacerts)
    :ok = :public_key.cacerts_load(String.to_charlist(cacertfile))

    on_exit(fn ->
      :public_key.cacerts_clear()
      Application.delete_env(:req_llm, :http2_duplex_session_test_pid)
    end)

    {:ok, server} =
      start_supervised(
        Supervisor.child_spec(
          {Bandit,
           plug: Router,
           scheme: :https,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false,
           thousand_island_options: [transport_options: server_tls_options]},
          id: :http2_server
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    {:ok, base_url: "https://localhost:#{port}"}
  end

  test "streams request data while echoed response data arrives in order", %{base_url: base_url} do
    {:ok, session} =
      Session.start_link(
        "post",
        base_url <> "/echo?stream=1",
        [{"Host", "ignored.example"}, {"content-type", "application/octet-stream"}],
        self()
      )

    assert :ok = Session.await_connected(session)

    assert_receive {:request, "POST", "localhost", "/echo", "stream=1", headers}, 2_000
    assert headers["content-type"] == "application/octet-stream"
    refute Map.get(headers, "host") == "ignored.example"

    assert :ok = Session.send_data(session, "first")
    assert_receive {:http2_duplex, ^session, {:data, "first"}}, 2_000

    assert :ok = Session.send_data(session, "second")
    assert_receive {:http2_duplex, ^session, {:data, "second"}}, 2_000

    assert :ok = Session.done_sending(session)
    assert :ok = Session.done_sending(session)

    assert_receive {:http2_duplex, ^session, {:done, 200, response_headers}}, 2_000
    assert {"x-echo", "yes"} in response_headers

    assert %{status: :closed, http_status: 200, resp_headers: ^response_headers} =
             Session.info(session)

    assert {:error, :closed} = Session.send_data(session, "late")
    assert {:error, :closed} = Session.await_connected(session)
    assert :ok = Session.close(session)
    refute Process.alive?(session)
  end

  test "splits a body larger than the HTTP/2 send window without losing bytes", %{
    base_url: base_url
  } do
    payload = :binary.copy("0123456789abcdef", 16_384)
    assert byte_size(payload) > 65_535

    {:ok, session} = Session.start_link("POST", base_url <> "/echo", [], self())

    assert :ok = Session.send_data(session, payload)
    assert :ok = Session.done_sending(session)

    assert collect_echo(session, "") == payload
    assert :ok = Session.close(session)
  end

  test "reports the HTTP status and headers of a rejected request", %{base_url: base_url} do
    {:ok, session} = Session.start_link("POST", base_url <> "/reject", [], self())

    assert :ok = Session.send_data(session, "payload")
    assert :ok = Session.done_sending(session)

    assert_receive {:rejected_body, "payload"}, 2_000
    assert_receive {:http2_duplex, ^session, {:data, "rejected"}}, 2_000
    assert_receive {:http2_duplex, ^session, {:done, 422, _headers}}, 2_000
    assert %{status: :closed, http_status: 422} = Session.info(session)
    assert :ok = Session.close(session)
  end

  test "reports a connection lost mid-stream as an error and refuses more data", %{
    base_url: base_url
  } do
    {:ok, session} = Session.start_link("POST", base_url <> "/echo", [], self())

    assert :ok = Session.send_data(session, "partial")
    assert_receive {:http2_duplex, ^session, {:data, "partial"}}, 2_000

    capture_log(fn -> :ok = stop_supervised(:http2_server) end)

    assert_receive {:http2_duplex, ^session, {:error, reason}}, 2_000
    assert %{status: {:error, ^reason}, http_status: 200} = Session.info(session)
    assert {:error, ^reason} = Session.send_data(session, "more")
    assert {:error, ^reason} = Session.done_sending(session)
    assert {:error, {:error, ^reason}} = Session.await_connected(session)
    refute_received {:http2_duplex, ^session, {:done, _status, _headers}}
    assert :ok = Session.close(session)
  end

  test "ignores messages that do not belong to the connection", %{base_url: base_url} do
    {:ok, session} = Session.start_link("POST", base_url <> "/echo", [], self())

    send(session, {:unrelated, :message})

    assert %{status: :open, http_status: nil} = Session.info(session)
    assert :ok = Session.close(session)
  end

  test "fails to start when the server cannot be reached" do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    assert {:error, %Mint.TransportError{reason: :econnrefused}} =
             Session.start_link("POST", "https://localhost:#{port}/echo", [], self())
  end

  defp collect_echo(session, acc) do
    receive do
      {:http2_duplex, ^session, {:data, data}} -> collect_echo(session, acc <> data)
      {:http2_duplex, ^session, {:done, 200, _headers}} -> acc
    after
      5_000 -> flunk("echo did not complete; received #{byte_size(acc)} bytes")
    end
  end

  defp write_cacertfile(cacerts) do
    path =
      Path.join(
        System.tmp_dir!(),
        "req_llm-http2-ca-#{System.unique_integer([:positive])}.pem"
      )

    pem_entries = Enum.map(cacerts, &{:Certificate, &1, :not_encrypted})
    File.write!(path, :public_key.pem_encode(pem_entries))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp tls_options do
    chain = %{
      root: [key: {:namedCurve, :secp256r1}, digest: :sha256],
      intermediates: [],
      peer: [
        key: {:namedCurve, :secp256r1},
        digest: :sha256,
        extensions: [{:Extension, {2, 5, 29, 17}, false, [{:dNSName, ~c"localhost"}]}]
      ]
    }

    data = :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})
    {Keyword.take(data[:server_config], [:cert, :key]), data[:client_config][:cacerts]}
  end
end

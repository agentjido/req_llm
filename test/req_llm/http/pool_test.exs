defmodule ReqLLM.HTTP.PoolTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Response

  defmodule SlowPlug do
    use Plug.Builder

    plug(:handle)

    def handle(conn, _opts) do
      case conn.request_path do
        "/slow" ->
          maybe_notify(conn)
          Process.sleep(250)
          Plug.Conn.send_resp(conn, 200, "slow-ok")

        _other ->
          Plug.Conn.send_resp(conn, 200, "fast-ok")
      end
    end

    defp maybe_notify(conn) do
      case Plug.Conn.get_req_header(conn, "x-notify-process") do
        [name] ->
          if pid = Process.whereis(String.to_existing_atom(name)) do
            send(pid, :slow_request_active)
          end

        _other ->
          :ok
      end
    end
  end

  describe "pool_options/1" do
    test "builds default HTTP/1 pool options and translates connect_options" do
      assert [protocols: [:http1]] = Pool.pool_options(%{})

      opts =
        Pool.pool_options(%{
          pool_max_idle_time: 10_000,
          inet6: true,
          connect_options: [
            timeout: 7_500,
            protocols: [:http1, :http2],
            hostname: "override.example.com",
            proxy: {:http, "proxy.local", 8080, []},
            proxy_headers: [{"proxy-authorization", "Basic abc"}],
            client_settings: [max_concurrent_streams: 50],
            transport_opts: [verify: :verify_none]
          ]
        })

      assert opts[:pool_max_idle_time] == 10_000
      assert opts[:protocols] == [:http1, :http2]
      assert opts[:conn_opts][:hostname] == "override.example.com"
      assert opts[:conn_opts][:proxy] == {:http, "proxy.local", 8080, []}
      assert opts[:conn_opts][:proxy_headers] == [{"proxy-authorization", "Basic abc"}]
      assert opts[:conn_opts][:client_settings] == [max_concurrent_streams: 50]
      assert opts[:conn_opts][:transport_opts][:timeout] == 7_500
      assert opts[:conn_opts][:transport_opts][:inet6] == true
      assert opts[:conn_opts][:transport_opts][:verify] == :verify_none
    end

    test "supports singular :protocol and raises ArgumentError on invalid connect_options" do
      opts = Pool.pool_options(connect_options: [protocol: :http2])
      assert opts[:protocols] == [:http2]

      assert_raise ArgumentError, fn ->
        Pool.pool_options(connect_options: [unknown_key: true])
      end

      assert_raise ArgumentError, fn ->
        Pool.pool_options(connect_options: "invalid")
      end
    end
  end

  describe "proxy_connection_options/2" do
    test "forces :passive mode on :http proxy connections and preserves :https" do
      http_req = Finch.build(:get, "http://example.com")
      https_req = Finch.build(:get, "https://example.com")

      http_opts =
        Pool.proxy_connection_options(
          http_req,
          proxy: {:http, "127.0.0.1", 8888, [mode: :active]}
        )

      assert http_opts[:proxy] == {:http, "127.0.0.1", 8888, [mode: :passive]}

      https_opts =
        Pool.proxy_connection_options(
          https_req,
          proxy: {:http, "127.0.0.1", 8888, [mode: :active]}
        )

      assert https_opts[:proxy] == {:http, "127.0.0.1", 8888, [mode: :active]}
    end
  end

  describe "resolve_finch_options/2" do
    test "clamps :infinity receive_timeout to 30_000 for default pool_timeout" do
      {finch_name, finch_opts, build_opts} =
        Pool.resolve_finch_options(%{receive_timeout: :infinity})

      assert finch_name == ReqLLM.Application.finch_name()
      assert finch_opts[:receive_timeout] == :infinity
      assert finch_opts[:pool_timeout] == 30_000
      assert build_opts == []
    end

    test "allows explicit pool_timeout override, nested finch keyword options, and unix_socket" do
      {finch_name, finch_opts, build_opts} =
        Pool.resolve_finch_options(%{
          finch: [name: :custom_finch, receive_timeout: 5_000, pool_tag: :tag1],
          pool_timeout: 12_000,
          unix_socket: "/tmp/reqllm.sock"
        })

      assert finch_name == :custom_finch
      assert finch_opts[:receive_timeout] == 5_000
      assert finch_opts[:pool_timeout] == 12_000
      assert build_opts == [pool_tag: :tag1, unix_socket: "/tmp/reqllm.sock"]
    end

    test "rejects invalid timeout values" do
      assert_raise Parameter, fn ->
        Pool.resolve_finch_options(%{receive_timeout: -1})
      end
    end
  end

  describe "prepare_request/3 and validate_http2_body_size/3" do
    test "preserves default :default pool_tag when no custom pool options apply" do
      finch_req = Finch.build(:get, "https://api.example.com/v1")
      assert {:ok, prepared, nil} = Pool.prepare_request(finch_req, %{}, ReqLLM.Finch)
      assert prepared.pool_tag == :default
    end

    test "sets deterministic pool_tag, IPv6 :inet6 + host, and HTTP proxy :passive" do
      v6_req = Finch.build(:get, "http://[::1]:8080/v1")

      assert {:ok, prepared_v6, v6_pool_opts} =
               Pool.prepare_request(
                 v6_req,
                 %{connect_options: [proxy: {:http, "127.0.0.1", 8080, []}]},
                 ReqLLM.Finch
               )

      assert {:req_llm, :default, hash1} = prepared_v6.pool_tag
      assert is_binary(hash1)
      assert List.keyfind(prepared_v6.headers, "host", 0) == {"host", "[::1]:8080"}
      assert v6_pool_opts[:conn_opts][:transport_opts][:inet6] == true
      assert v6_pool_opts[:conn_opts][:proxy] == {:http, "127.0.0.1", 8080, [mode: :passive]}

      assert {:ok, prepared_v6_again, _opts2} =
               Pool.prepare_request(
                 v6_req,
                 %{connect_options: [proxy: {:http, "127.0.0.1", 8080, []}]},
                 ReqLLM.Finch
               )

      assert prepared_v6_again.pool_tag == prepared_v6.pool_tag
    end

    test "blocks >64KB body on mixed HTTP/1+HTTP/2 pools and allows single protocols" do
      large_body = String.duplicate("x", 65_536)
      exact_boundary_body = String.duplicate("x", 65_535)

      large_req = Finch.build(:post, "https://api.example.com/v1", [], large_body)
      boundary_req = Finch.build(:post, "https://api.example.com/v1", [], exact_boundary_body)

      assert {:error, {:http2_body_too_large, 65_536, [:http1, :http2]}} =
               Pool.prepare_request(
                 large_req,
                 %{connect_options: [protocols: [:http1, :http2]]},
                 ReqLLM.Finch
               )

      assert {:ok, _req, _opts} =
               Pool.prepare_request(
                 boundary_req,
                 %{connect_options: [protocols: [:http1, :http2]]},
                 ReqLLM.Finch
               )

      assert {:ok, _req1, _opts1} =
               Pool.prepare_request(
                 large_req,
                 %{connect_options: [protocols: [:http1]]},
                 ReqLLM.Finch
               )

      assert {:ok, _req2, _opts2} =
               Pool.prepare_request(
                 large_req,
                 %{connect_options: [protocols: [:http2]]},
                 ReqLLM.Finch
               )
    end
  end

  describe "dynamic pool execution and NimblePool timeout rescue" do
    test "starts and reuses dynamic pools via Client against Bandit" do
      bandit =
        start_supervised!(
          {Bandit, plug: SlowPlug, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      finch_name = :"test_pool_#{System.unique_integer([:positive])}"
      start_supervised!({Finch, name: finch_name})

      opts = [
        method: :get,
        url: "http://127.0.0.1:#{port}/fast",
        finch: finch_name,
        connect_options: [protocols: [:http1], timeout: 2_000],
        pool_max_idle_time: 5_000
      ]

      assert {:ok, %Response{status: 200, body: "fast-ok"}} = Client.request(opts)
      assert {:ok, %Response{status: 200, body: "fast-ok"}} = Client.request(opts)
    end

    test "rescues Finch NimblePool checkout timeouts into ReqLLM.Error.API.Request" do
      bandit =
        start_supervised!(
          {Bandit, plug: SlowPlug, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
      finch_name = :"tight_pool_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Finch, name: finch_name, pools: %{default: [size: 1, count: 1, protocols: [:http1]]}}
      )

      notify_name = :"slow_notify_#{System.unique_integer([:positive])}"
      Process.register(self(), notify_name)

      slow_task =
        Task.async(fn ->
          Client.request(
            method: :get,
            url: "http://127.0.0.1:#{port}/slow",
            headers: [{"x-notify-process", Atom.to_string(notify_name)}],
            finch: finch_name,
            receive_timeout: 5_000
          )
        end)

      assert_receive :slow_request_active, 2_000

      assert {:error, %RequestError{request_body: ~s({"q":"hi"})}} =
               Client.request(
                 method: :post,
                 url: "http://127.0.0.1:#{port}/fast",
                 finch: finch_name,
                 json: %{q: "hi"},
                 pool_timeout: 5,
                 max_retries: 0
               )

      assert {:ok, %Response{status: 200, body: "slow-ok"}} = Task.await(slow_task)
    end

    test "reraises unrelated RuntimeError outside NimblePool checkout" do
      assert_raise RuntimeError, "unrelated", fn ->
        Pool.with_nimble_pool_rescue("body", fn -> raise "unrelated" end)
      end
    end
  end

  test "pool configuration validates connection options and custom Finch names" do
    assert Pool.pool_options(%{connect_options: nil}) ==
             Pool.pool_options(%{connect_options: %{}})

    assert Pool.pool_options(%{connect_options: %{timeout: 100}}) ==
             Pool.pool_options(connect_options: [timeout: 100])

    assert_raise ArgumentError, fn -> Pool.pool_options(connect_options: [:bad]) end

    for bad <- [[:invalid], %{name: :invalid}],
        do: assert_raise(Parameter, fn -> Pool.resolve_finch_options(%{finch: bad}) end)

    assert Pool.normalize_error_request_body(["a", ["b"]]) == "ab"
    assert is_nil(Pool.normalize_error_request_body([:bad]))
  end
end

defmodule ReqLLM.HTTP.ClientTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Error.API.Timeout, as: TimeoutError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response

  defmodule FakeAdapter do
    def request(req, pid) when is_pid(pid) do
      send(pid, {:adapter_request, req})

      resp =
        Response.new(
          status: 200,
          headers: [{"content-type", "application/json"}],
          body: ~s({"via":"module"})
        )

      {:ok, resp}
    end

    def request(req, response_fn) when is_function(response_fn, 1) do
      response_fn.(req)
    end

    def stream(req, stream_fn, acc, fun) when is_function(stream_fn, 3) do
      stream_fn.(req, acc, fun)
    end
  end

  defmodule TestServerPlug do
    use Plug.Builder

    plug(:handle)

    def handle(conn, _opts) do
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      dispatch(conn, conn.request_path, raw_body)
    end

    defp dispatch(conn, "/echo", raw_body) do
      headers = Map.new(conn.req_headers)

      body =
        Jason.encode!(%{
          "method" => conn.method,
          "path" => conn.request_path,
          "query" => conn.query_string,
          "headers" => headers,
          "body" => raw_body
        })

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end

    defp dispatch(conn, "/gzip", _raw_body) do
      accept_encoding = Plug.Conn.get_req_header(conn, "accept-encoding")
      payload = Jason.encode!(%{"accept_encoding" => accept_encoding, "compressed" => true})

      conn
      |> Plug.Conn.put_resp_header("content-encoding", "gzip")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, :zlib.gzip(payload))
    end

    defp dispatch(conn, "/gzip-bomb", _raw_body) do
      payload = String.duplicate("A", 4096)

      conn
      |> Plug.Conn.put_resp_header("content-encoding", "gzip")
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, :zlib.gzip(payload))
    end

    defp dispatch(conn, "/bad-gateway", _raw_body) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(502, "<html><body>502 Bad Gateway</body></html>")
    end

    defp dispatch(conn, "/slow", _raw_body) do
      Process.sleep(150)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"slow":true}))
    end

    defp dispatch(conn, "/redirect/same-origin", _raw_body) do
      conn
      |> Plug.Conn.put_resp_header("location", "/echo?from=redirect")
      |> Plug.Conn.send_resp(302, "redirecting")
    end

    defp dispatch(conn, "/redirect/307", _raw_body) do
      conn
      |> Plug.Conn.put_resp_header("location", "/echo?kind=307")
      |> Plug.Conn.send_resp(307, "")
    end

    defp dispatch(conn, "/redirect/loop", _raw_body) do
      conn
      |> Plug.Conn.put_resp_header("location", "/redirect/loop")
      |> Plug.Conn.send_resp(302, "")
    end

    defp dispatch(conn, "/redirect/cross-origin", _raw_body) do
      target =
        conn
        |> Plug.Conn.get_req_header("x-target-url")
        |> List.first()

      conn
      |> Plug.Conn.put_resp_header("location", target)
      |> Plug.Conn.send_resp(302, "")
    end

    defp dispatch(conn, "/stream/sse", _raw_body) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, "data: one\n\n")
      {:ok, conn} = Plug.Conn.chunk(conn, "data: two\n\n")
      conn
    end

    defp dispatch(conn, _other, _raw_body) do
      Plug.Conn.send_resp(conn, 404, "not found")
    end
  end

  defmodule CountingRetryPlug do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      counter = Keyword.fetch!(opts, :counter)
      attempt = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)
      mode = Plug.Conn.get_req_header(conn, "x-retry-mode") |> List.first()

      if mode == "stream-retry-once" do
        send(opts[:owner], {:wire, attempt, Plug.Conn.get_req_header(conn, "x-attempt")})
      end

      do_handle(conn, mode, attempt)
    end

    defp do_handle(conn, "retry-after-5s", _attempt) do
      conn
      |> Plug.Conn.put_resp_header("retry-after", "5")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(429, ~s({"error":"rate_limited"}))
    end

    defp do_handle(conn, "fail-once", 1) do
      x_attempt = Plug.Conn.get_req_header(conn, "x-attempt") |> List.first()

      conn
      |> Plug.Conn.put_resp_header("x-seen-attempt", x_attempt || "")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(503, ~s({"error":"busy"}))
    end

    defp do_handle(conn, "fail-once", attempt) do
      x_attempt = Plug.Conn.get_req_header(conn, "x-attempt") |> List.first()

      body =
        Jason.encode!(%{
          "server_attempt" => attempt,
          "header_attempt" => x_attempt
        })

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end

    defp do_handle(conn, "stream-retry-once", 1) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(429, ~s({"error":{"message":"slow down"}}))
    end

    defp do_handle(conn, "stream-retry-once", _attempt) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, "data: recovered\n\n")
      conn
    end

    defp do_handle(conn, "always-400", _attempt) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(400, ~s({"error":{"message":"bad request"}}))
    end

    defp do_handle(conn, _mode, attempt) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(503, Jason.encode!(%{"attempt" => attempt}))
    end
  end

  describe "adapter seam" do
    test "supports {module, arg} and 1-arity fun adapters for buffered requests" do
      req =
        Request.new(
          method: :post,
          url: "https://api.example.com/v1/messages",
          json: %{hello: "world"},
          auth: {:bearer, "tok-1"},
          before_attempt: fn r -> Request.put_header(r, "x-signed", "yes") end,
          adapter: {FakeAdapter, self()}
        )

      assert {:ok, %Response{status: 200, body: %{"via" => "module"}}} = Client.request(req)
      assert_received {:adapter_request, sent_req}
      assert sent_req.method == :post
      assert Request.build_url(sent_req) == "https://api.example.com/v1/messages"
      assert sent_req.body == ~s({"hello":"world"})
      assert Request.get_header(sent_req, "authorization") == "Bearer tok-1"
      assert Request.get_header(sent_req, "x-signed") == "yes"

      fun_adapter = fn seen_req ->
        {:ok,
         Response.new(
           status: 201,
           headers: [{"content-type", "application/json"}],
           body: Jason.encode!(%{url: Request.build_url(seen_req)})
         )}
      end

      assert {:ok, %Response{status: 201, body: %{"url" => "https://api.example.com/v1/echo"}}} =
               Client.request(
                 method: :get,
                 base_url: "https://api.example.com/v1",
                 url: "/echo",
                 adapter: fun_adapter
               )

      assert {:error, %Parameter{}} =
               Client.request(url: "https://api.example.com", adapter: :bad_adapter)
    end

    test "retries a stream transport error before the first data chunk" do
      counter = start_supervised!({Agent, fn -> 0 end}, id: :stream_adapter_counter)

      pre_chunk_adapter = fn _req, acc, fun ->
        attempt = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)
        acc = fun.({:status, 200}, acc)
        acc = fun.({:headers, [{"content-type", "text/event-stream"}]}, acc)

        if attempt == 1 do
          {:error, %Mint.TransportError{reason: :closed}, acc}
        else
          acc = fun.({:data, "ok"}, acc)
          {:ok, acc}
        end
      end

      assert {:ok, [status: 200, headers: [{"content-type", "text/event-stream"}], data: "ok"]} =
               stream_with_adapter(pre_chunk_adapter, 2)

      assert Agent.get(counter, & &1) == 2
    end

    test "halts after a stream transport error following the first data chunk" do
      post_chunk_counter = start_supervised!({Agent, fn -> 0 end}, id: :post_chunk_counter)

      post_chunk_adapter = fn _req, acc, fun ->
        Agent.update(post_chunk_counter, &(&1 + 1))
        acc = fun.({:status, 200}, acc)
        acc = fun.({:headers, []}, acc)
        acc = fun.({:data, "partial"}, acc)
        {:error, %Mint.TransportError{reason: :closed}, acc}
      end

      assert {:error, %Mint.TransportError{reason: :closed}} =
               stream_with_adapter(post_chunk_adapter, 3)

      assert Agent.get(post_chunk_counter, & &1) == 1
    end
  end

  describe "Bandit buffered requests, encoding, decompression, hooks, and Finch #265" do
    test "encodes json and auth, sets headers, and decodes JSON response" do
      base_url = start_test_server()

      assert {:ok, %Response{status: 200, body: body, raw_body: raw_body}} =
               Client.request(
                 method: :post,
                 base_url: base_url,
                 url: "/echo",
                 params: [a: "1", b: "2"],
                 auth: {:bearer, "secret-token"},
                 json: %{prompt: "hello"}
               )

      assert is_binary(raw_body)
      assert body["method"] == "POST"
      assert body["path"] == "/echo"
      assert body["query"] == "a=1&b=2"
      assert body["headers"]["authorization"] == "Bearer secret-token"
      assert body["headers"]["content-type"] == "application/json"
      assert Jason.decode!(body["body"]) == %{"prompt" => "hello"}
    end

    test "decompresses gzip when compressed: true and enforces max_decompressed_bytes" do
      base_url = start_test_server()

      assert {:ok, %Response{status: 200, body: decoded} = resp} =
               Client.request(
                 method: :get,
                 url: base_url <> "/gzip",
                 compressed: true
               )

      assert decoded["compressed"] == true
      assert hd(decoded["accept_encoding"]) =~ "gzip"
      assert Response.get_header(resp, "content-encoding") == nil

      assert {:error, %ResponseError{}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/gzip-bomb",
                 compressed: true,
                 max_decompressed_bytes: 256
               )
    end

    test "returns non-2xx HTML response bodies untouched and skips post_decode on non-2xx" do
      base_url = start_test_server()
      test_pid = self()

      assert {:ok, %Response{status: 502, body: html}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/bad-gateway",
                 max_retries: 0,
                 post_decode: fn resp ->
                   send(test_pid, :unexpected_post_decode)
                   resp
                 end
               )

      assert html == "<html><body>502 Bad Gateway</body></html>"
      refute_received :unexpected_post_decode
    end

    test "runs on_finch_request before transport and post_decode on 2xx responses" do
      base_url = start_test_server()

      assert {:ok, %Response{status: 200, body: body, private: %{post_decoded: true}}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/echo",
                 on_finch_request: fn finch_req ->
                   %{finch_req | headers: finch_req.headers ++ [{"x-finch-hook", "applied"}]}
                 end,
                 post_decode: fn resp -> Response.put_private(resp, :post_decoded, true) end
               )

      assert body["headers"]["x-finch-hook"] == "applied"
    end

    test "rejects >64KB request body on mixed HTTP/1+HTTP/2 pool before sending" do
      assert {:error, %RequestError{}} =
               Client.request(
                 method: :post,
                 url: "http://127.0.0.1:1/unused",
                 body: String.duplicate("a", 65_536),
                 connect_options: [protocols: [:http1, :http2]],
                 max_retries: 0
               )
    end
  end

  describe "redirects" do
    test "defaults to redirect: false and returns 302 untouched" do
      base_url = start_test_server()

      assert {:ok, %Response{status: 302, body: "redirecting"} = resp} =
               Client.request(
                 method: :get,
                 url: base_url <> "/redirect/same-origin"
               )

      assert Response.get_header(resp, "location") == "/echo?from=redirect"
    end

    test "follows same-origin 302 POST->GET rewrite preserving auth and 307 preserves body" do
      base_url = start_test_server()

      assert {:ok, %Response{status: 200, body: body}} =
               Client.request(
                 method: :post,
                 url: base_url <> "/redirect/same-origin",
                 auth: {:bearer, "keep-me"},
                 json: %{payload: "dropped"},
                 redirect: true
               )

      assert body["method"] == "GET"
      assert body["query"] == "from=redirect"
      assert body["body"] == ""
      assert body["headers"]["authorization"] == "Bearer keep-me"
      refute Map.has_key?(body["headers"], "content-type")

      assert {:ok, %Response{status: 200, body: body_307}} =
               Client.request(
                 method: :post,
                 url: base_url <> "/redirect/307",
                 json: %{keep: true},
                 redirect: true
               )

      assert body_307["method"] == "POST"
      assert Jason.decode!(body_307["body"]) == %{"keep" => true}
    end

    test "strips credentials, signers, userinfo, and secret query params cross-origin" do
      origin_url = start_test_server()
      other_url = start_test_server()

      signed_url =
        String.replace(other_url, "http://", "http://alice:secret@") <>
          "/echo?api_key=leak1&key=leak2&access_token=leak3&keep=safe"

      assert {:ok, %Response{status: 200, body: body}} =
               Client.request(
                 method: :post,
                 url: origin_url <> "/redirect/cross-origin",
                 params: [api_key: "orig_secret"],
                 headers: [
                   {"x-target-url", signed_url},
                   {"x-api-key", "secret-x"},
                   {"Xi-Api-Key", "secret-eleven"},
                   {"api-key", "secret-y"},
                   {"x-goog-api-key", "secret-goog"},
                   {"x-amz-security-token", "secret-sts"},
                   {"cookie", "session=xyz"},
                   {"proxy-authorization", "Basic p"},
                   {"x-safe-header", "preserved"}
                 ],
                 auth: {:bearer, "auth-secret"},
                 before_attempt: fn req ->
                   Request.put_header(req, "authorization", "Signed v4")
                 end,
                 on_finch_request: fn req ->
                   %{req | headers: [{"xi-api-key", "from-hook"} | req.headers]}
                 end,
                 json: %{a: 1},
                 redirect: true
               )

      refute Map.has_key?(body["headers"], "authorization")
      refute Map.has_key?(body["headers"], "x-api-key")
      refute Map.has_key?(body["headers"], "xi-api-key")
      refute Map.has_key?(body["headers"], "api-key")
      refute Map.has_key?(body["headers"], "x-goog-api-key")
      refute Map.has_key?(body["headers"], "x-amz-security-token")
      refute Map.has_key?(body["headers"], "cookie")
      refute Map.has_key?(body["headers"], "proxy-authorization")
      assert body["headers"]["x-safe-header"] == "preserved"
      assert body["query"] == "keep=safe"
    end

    test "a new host receives no credentials from nested hooks" do
      origin = start_test_server()
      target = String.replace(origin, "127.0.0.1", "localhost") <> "/echo"
      owner = self()

      hook = fn req ->
        send(owner, {:hook_host, req.host})
        %{req | headers: [{"authorization", "Bearer fixture-only"} | req.headers]}
      end

      assert {:ok, %Response{status: 200, body: body}} =
               Client.request(
                 url: origin <> "/redirect/cross-origin",
                 headers: [{"x-target-url", target}, {"x-safe", "ok"}],
                 options: %{on_finch_request: hook},
                 redirect: true
               )

      assert_received {:hook_host, "127.0.0.1"}
      refute_received {:hook_host, _}
      assert body["headers"]["host"] =~ "localhost:"
      assert body["headers"]["x-safe"] == "ok"
      refute Map.has_key?(body["headers"], "authorization")
    end

    test "returns error when max_redirects is exceeded" do
      base_url = start_test_server()

      assert {:error, %RequestError{}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/redirect/loop",
                 redirect: true,
                 max_redirects: 2
               )
    end
  end

  describe "retries, before_attempt re-invocation, and TimeoutBudget" do
    test "defaults buffered to retry POST; safe_transient skips POST; appends hooks" do
      {base_url, counter} = start_counting_server()

      assert {:ok, %Response{status: 503, body: safe_post_body}} =
               Client.request(
                 method: :post,
                 url: base_url <> "/test",
                 json: %{ok: true},
                 retry: :safe_transient,
                 max_retries: 2,
                 retry_delay: 1
               )

      assert safe_post_body["attempt"] == 1
      Agent.update(counter, fn _ -> 0 end)

      attempt_counter = start_supervised!({Agent, fn -> 0 end}, id: :signer_counter)
      test_pid = self()

      before_attempt = fn req ->
        n = Agent.get_and_update(attempt_counter, fn c -> {c + 1, c + 1} end)
        Request.put_header(req, "x-attempt", Integer.to_string(n))
      end

      base_req =
        Request.new(
          method: :post,
          url: base_url <> "/test",
          headers: [{"x-retry-mode", "fail-once"}],
          before_attempt: before_attempt
        )

      assert {:ok, %Response{status: 200, body: retried_body}} =
               Client.request(base_req,
                 before_attempt: fn req -> Request.put_header(req, "x-appended", "yes") end,
                 max_retries: 2,
                 retry_delay: 1,
                 on_retry: fn event -> send(test_pid, {:retry_event, event}) end
               )

      assert retried_body == %{"server_attempt" => 2, "header_attempt" => "2"}
      assert_received {:retry_event, %{attempt: 1, next_attempt: 2, http_status: 503}}

      chained_req =
        Request.new(
          url: "https://api.example.com/v1/chain",
          before_attempt: fn r -> Request.put_header(r, "x-a", "1") end,
          adapter: {FakeAdapter, self()}
        )

      assert {:ok, _resp} =
               Client.request(
                 chained_req,
                 before_attempt: fn r -> Request.put_header(r, "x-b", "2") end
               )

      assert_received {:adapter_request, sent_chain}
      assert Request.get_header(sent_chain, "x-a") == "1"
      assert Request.get_header(sent_chain, "x-b") == "2"

      Agent.update(counter, fn _ -> 0 end)

      assert {:ok, %Response{status: 503}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/test",
                 retry: false,
                 max_retries: 2
               )

      assert Agent.get(counter, & &1) == 1
    end

    test "supports codex retry, Finch.TransportError unwrapping, and 0ms transport delay" do
      attempts = start_supervised!({Agent, fn -> 0 end}, id: :transport_retry_counter)
      test_pid = self()

      adapter = fn _req ->
        n = Agent.get_and_update(attempts, fn c -> {c + 1, c + 1} end)

        if n == 1 do
          {:error, Finch.TransportError.from_mint(%Mint.TransportError{reason: :closed})}
        else
          {:ok, Response.new(status: 200, body: "ok")}
        end
      end

      assert {:ok, %Response{status: 200, body: "ok"}} =
               Client.request(
                 method: :post,
                 url: "https://api.example.com/v1/chat",
                 adapter: adapter,
                 max_retries: 2,
                 on_retry: fn ev -> send(test_pid, {:transport_retry, ev}) end
               )

      assert Agent.get(attempts, & &1) == 2
      assert_received {:transport_retry, %{attempt: 1, delay: 0, http_status: nil}}

      codex_attempts = start_supervised!({Agent, fn -> 0 end}, id: :codex_counter)

      codex_adapter = fn _req ->
        Agent.update(codex_attempts, &(&1 + 1))

        {:ok,
         Response.new(
           status: 502,
           headers: [{"retry-after", "60"}],
           body: "bad gateway"
         )}
      end

      assert {:ok, %Response{status: 502}} =
               Client.request(
                 method: :post,
                 url: "https://api.example.com/v1/codex",
                 adapter: codex_adapter,
                 retry: :codex,
                 max_retries: 1,
                 total_timeout: 1_500
               )

      assert Agent.get(codex_attempts, & &1) == 2
    end

    test "clamps retry_after against TimeoutBudget and stops retries when budget exceeded" do
      {base_url, counter} = start_counting_server()
      start_ms = System.monotonic_time(:millisecond)

      assert {:ok, %Response{status: 429}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/test",
                 headers: [{"x-retry-mode", "retry-after-5s"}],
                 max_retries: 2,
                 total_timeout: 120
               )

      elapsed = System.monotonic_time(:millisecond) - start_ms
      assert elapsed < 1_000
      assert Agent.get(counter, & &1) == 1
    end

    test "returns Timeout error on slow request and reraises task exceptions" do
      base_url = start_test_server()

      model = %LLMDB.Model{provider: :test, id: "client-timeout"}
      context = ReqLLM.Telemetry.lifecycle_context(model, [], [operation: :chat], nil)
      event = [:req_llm, :request, :exception]
      ReqLLM.Test.TelemetryEvents.attach([event], model.id)

      assert {:error, %TimeoutError{kind: :total, timeout: 40}} =
               Client.request(
                 method: :get,
                 url: base_url <> "/slow",
                 telemetry_context: context,
                 total_timeout: 40,
                 max_retries: 0
               )

      assert_received {:telemetry_event, ^event, _, %{request_id: id}}
      assert id == context.request_id
      refute_received {:telemetry_event, ^event, _, _}

      assert_raise RuntimeError, "boom", fn ->
        Client.request(
          url: "https://api.example.com",
          total_timeout: 500,
          adapter: fn _req -> raise "boom" end
        )
      end
    end
  end

  describe "stream/4" do
    test "streams status, headers, and data chunks in caller process over Bandit" do
      base_url = start_test_server()
      caller_pid = self()

      assert {:ok, events} =
               Client.stream(
                 [method: :get, url: base_url <> "/stream/sse", total_timeout: 2_000],
                 [],
                 fn event, acc ->
                   send(caller_pid, {:stream_pid, self()})
                   acc ++ [event]
                 end
               )

      assert_received {:stream_pid, ^caller_pid}
      assert {:status, 200} in events
      assert Enum.any?(events, &match?({:headers, _}, &1))
      data = for {:data, chunk} <- events, into: "", do: chunk
      assert data == "data: one\n\ndata: two\n\n"
    end

    test "uses the prepared first request and runs each hook once per wire attempt" do
      {url, counter} = start_counting_server()
      owner = self()
      attempts = :atomics.new(1, [])

      request =
        Request.new(
          method: :post,
          url: url <> "/stream",
          headers: [{"x-retry-mode", "stream-retry-once"}],
          json: %{stream: true},
          max_retries: 1,
          retry_delay: 0,
          before_attempt: fn req ->
            index = :atomics.add_get(attempts, 1, 1)

            req
            |> Request.put_header("x-attempt", Integer.to_string(index))
            |> Request.put_option(:pool_timeout, 5000 + index)
          end,
          on_finch_request: fn req ->
            send(owner, {:hook, :outer, req.headers})
            req
          end,
          options: %{
            on_finch_request: fn req ->
              send(owner, {:hook, :nested, req.headers})
              req
            end
          }
        )

      assert {:ok, prepared} = Client.prepare_stream(request)
      assert {"x-attempt", "1"} in prepared.finch_request.headers
      assert prepared.finch_options[:pool_timeout] == 5001
      assert Agent.get(counter, & &1) == 0

      assert {:ok, events} =
               Client.stream_prepared(prepared, [], &[&1 | &2], fn info ->
                 send(owner, {:retry, info})
               end)

      assert_received {:retry, %{attempt: 1, next_attempt: 2, http_status: 429}}
      refute_received {:retry, _}
      assert :atomics.get(attempts, 1) == 2
      assert Agent.get(counter, & &1) == 2

      for attempt <- [1, 2] do
        value = Integer.to_string(attempt)

        for step <- [:outer, :nested] do
          assert_received {:hook, actual, headers}
          assert actual == step
          assert {"x-attempt", value} in headers
        end

        assert_received {:wire, ^attempt, [^value]}
      end

      refute_received {:hook, _, _}

      assert [{:status, 200}, {:headers, _}, {:data, "data: recovered\n\n"}] =
               Enum.reverse(events)
    end

    test "retries 429 cleanly and maps exhausted errors via HTTP.ErrorMapping" do
      {base_url, counter} = start_counting_server()

      assert {:ok, events} =
               Client.stream(
                 [
                   method: :post,
                   url: base_url <> "/stream",
                   headers: [{"x-retry-mode", "stream-retry-once"}],
                   json: %{stream: true}
                 ],
                 [],
                 fn event, acc -> acc ++ [event] end,
                 max_retries: 2,
                 retry_delay: 1
               )

      assert {:status, 200} in events
      refute Enum.any?(events, &match?({:status, 429}, &1))
      data = for {:data, chunk} <- events, into: "", do: chunk
      assert data == "data: recovered\n\n"
      assert Agent.get(counter, & &1) == 2

      test_pid = self()

      assert {:error, %RequestError{status: 400}} =
               Client.stream(
                 [
                   method: :post,
                   url: base_url <> "/stream",
                   headers: [{"x-retry-mode", "always-400"}],
                   json: %{stream: true}
                 ],
                 [],
                 fn event, acc ->
                   send(test_pid, {:stream_event, event})
                   acc ++ [event]
                 end,
                 max_retries: 2
               )

      assert_received {:stream_event, {:status, 400}}
      assert_received {:stream_event, {:headers, _}}
    end
  end

  defp stream_with_adapter(adapter, max_retries) do
    Client.stream(
      [url: "https://api.example.com/stream", adapter: {FakeAdapter, adapter}],
      [],
      fn event, acc -> acc ++ [event] end,
      max_retries: max_retries,
      retry_delay: 1
    )
  end

  defp start_test_server do
    bandit =
      start_supervised!(
        {Bandit, plug: TestServerPlug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: {:test_server, System.unique_integer([:positive])}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    "http://127.0.0.1:#{port}"
  end

  defp start_counting_server do
    counter =
      start_supervised!(
        {Agent, fn -> 0 end},
        id: {:counter, System.unique_integer([:positive])}
      )

    bandit =
      start_supervised!(
        {Bandit,
         plug: {CountingRetryPlug, counter: counter, owner: self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: {:counting_server, System.unique_integer([:positive])}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    {"http://127.0.0.1:#{port}", counter}
  end

  test "per-call options merge with the original request without mutating it" do
    adapter = fn request ->
      assert request.private == %{a: 1, b: 2}
      assert request.params == [a: 1, b: 2]
      assert Request.get_header(request, "authorization") == "Custom abc"
      assert Request.get_header(request, "x-test") == "y"
      assert length(request.on_finch_request) == 2
      Response.new(status: 200, body: "ok")
    end

    req =
      Request.new(
        url: "https://offline.invalid",
        adapter: adapter,
        private: %{a: 1},
        params: %{a: 1},
        on_finch_request: &Function.identity/1
      )

    opts = [
      headers: [{"x-test", "y"}],
      params: %{b: 2},
      private: [b: 2],
      options: [auth: "Custom abc", total_timeout: :infinity],
      on_finch_request: &Function.identity/1,
      post_decode: fn r -> %{r | body: r.body <> "!"} end
    ]

    assert {:ok, %{body: "ok!"}} = Client.request(req, opts)
    assert req.params == [a: 1]
    assert req.private == %{a: 1}
  end

  test "invalid authentication and time budgets stop before the adapter" do
    req =
      Request.new(
        url: "https://offline.invalid",
        adapter: fn _ -> flunk("unexpected request") end
      )

    for opts <- [[auth: :invalid], [total_timeout: :invalid]],
        do: assert({:error, %Parameter{}} = Client.request(req, opts))

    assert {:error, %TimeoutError{}} = Client.request(req, total_timeout: 0)
  end

  test "custom retry callbacks get one attempt and clamp negative delays" do
    adapter = fn _ -> Response.new(status: 503, body: "busy") end

    retry = fn target ->
      send(self(), {:attempt, target.status})
      true
    end

    delay = fn _ -> -10 end

    assert {:ok, %Response{status: 503}} =
             Client.request(
               url: "https://offline.invalid",
               adapter: adapter,
               retry: retry,
               retry_delay: delay,
               max_retries: 1
             )

    assert_received {:attempt, 503}
    refute_received {:attempt, _}
  end

  test "a 303 clears the body of a POST but preserves HEAD" do
    for {method, expected} <- [{:post, :get}, {:head, :head}] do
      adapter = fn request ->
        case Request.build_uri(request).path do
          "/start" ->
            Response.new(status: 303, headers: [{"location", "/end"}])

          "/end" ->
            assert request.method == expected
            assert request.body == nil
            Response.new(status: 204)
        end
      end

      assert {:ok, %{status: 204}} =
               Client.request(
                 url: "https://offline.invalid/start",
                 auth: false,
                 method: method,
                 body: if(method == :post, do: "payload"),
                 adapter: adapter,
                 redirect: true
               )
    end
  end

  test "stream preparation composes Finch hooks in order and stops after an invalid hook" do
    first = fn finch -> %{finch | path: "/first"} end
    second = fn finch -> %{finch | path: finch.path <> "/second"} end
    req = Request.new(url: "https://offline.invalid", on_finch_request: [first, second])
    assert {:ok, %{finch_request: %{path: "/first/second"}}} = Client.prepare_stream(req)

    for bad <- [fn _ -> :bad end, :bad] do
      hooks = [first, bad, fn _ -> flunk("invalid request reached next hook") end]
      assert {:error, %Parameter{}} = Client.prepare_stream(%{req | on_finch_request: hooks})
    end
  end

  test "stream trailers reach the caller only after successful status" do
    for status <- [200, 400] do
      adapter = fn _, state, reduce ->
        events = [
          {:status, status},
          {:headers, []},
          {:data, "body"},
          {:trailers, [{"X-End", "ok"}]},
          :done
        ]

        {:ok, Enum.reduce(events, state, reduce)}
      end

      req = Request.new(url: "https://offline.invalid", adapter: adapter, retry: false)
      result = Client.stream(req, [], fn event, acc -> [event | acc] end)

      if status == 200 do
        assert {:ok, events} = result
        assert {:trailers, [{"x-end", "ok"}]} in events
      else
        assert {:error, %{status: 400}} = result
      end
    end
  end

  test "a non-HTTP redirect fails without a second request" do
    adapter = fn _ ->
      Response.new(status: 302, headers: [{"location", "ftp://offline.invalid/f"}])
    end

    assert {:error, %Parameter{}} =
             Client.request(url: "https://offline.invalid", adapter: adapter, redirect: true)
  end
end

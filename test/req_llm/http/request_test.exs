defmodule ReqLLM.HTTP.RequestTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response

  describe "new/1" do
    test "splits struct fields and HTTP options cleanly" do
      req =
        Request.new(
          method: :post,
          url: "/chat/completions",
          base_url: "https://api.example.com/v1",
          headers: [{"Authorization", "Bearer tok"}, {"X-Custom", "1"}],
          params: [foo: "bar"],
          json: %{model: "gpt-4"},
          receive_timeout: 15_000,
          max_retries: 2,
          private: %{trace: :ok}
        )

      assert req.method == :post
      assert req.url == "/chat/completions"
      assert req.base_url == "https://api.example.com/v1"
      assert req.headers == [{"authorization", "Bearer tok"}, {"x-custom", "1"}]
      assert req.params == [foo: "bar"]
      assert req.options[:json] == %{model: "gpt-4"}
      assert req.options[:receive_timeout] == 15_000
      assert req.options[:max_retries] == 2
      assert req.private == %{trace: :ok}
    end

    test "accepts a map and returns an existing struct unchanged" do
      req = Request.new(%{method: :get, url: "https://example.com", max_retries: 1})
      assert req.method == :get
      assert req.options == %{max_retries: 1}
      assert Request.new(req) == req
    end
  end

  describe "URL resolution and duplicate query params" do
    test "preserves base_url path prefix when joining relative paths" do
      req =
        Request.new(
          base_url: "https://api.example.com/v1",
          url: "/chat/completions"
        )

      assert Request.build_url(req) == "https://api.example.com/v1/chat/completions"
    end

    test "handles trailing slashes, missing url, and dynamic base_url function" do
      req1 = Request.new(base_url: "https://api.example.com/v1/", url: "models")
      assert Request.build_url(req1) == "https://api.example.com/v1/models"

      req2 = Request.new(base_url: fn -> "https://api.example.com/v2" end, url: nil)
      assert Request.build_url(req2) == "https://api.example.com/v2"
    end

    test "absolute url overrides base_url completely" do
      req =
        Request.new(
          base_url: "https://api.example.com/v1",
          url: "https://upload.example.com/files/123"
        )

      assert Request.build_url(req) == "https://upload.example.com/files/123"
    end

    test "preserves duplicate query param keys and merges with existing query string" do
      req =
        Request.new(
          base_url: "https://api.example.com/v1",
          url: "/responses?include[]=zero&existing=yes",
          params: [{:"include[]", "a"}, {:"include[]", "b"}, {:flag, "true"}]
        )

      built = Request.build_url(req)
      uri = URI.parse(built)
      decoded = uri.query |> URI.query_decoder() |> Enum.to_list()

      assert uri.path == "/v1/responses"

      assert decoded == [
               {"include[]", "zero"},
               {"existing", "yes"},
               {"include[]", "a"},
               {"include[]", "b"},
               {"flag", "true"}
             ]
    end
  end

  describe "host_header/1" do
    test "formats bracketed Host headers for IPv6 literals and preserves IPv4 hosts" do
      v6_req = Request.new(url: "http://[::1]:8080/v1")
      assert v6_req |> Request.build_uri() |> Request.host_header() == "[::1]:8080"

      v6_default_port = URI.parse("https://[2001:db8::1]/v1")
      assert Request.host_header(v6_default_port) == "[2001:db8::1]"

      v4_req = Request.new(url: "http://127.0.0.1:4000/v1")
      assert v4_req |> Request.build_uri() |> Request.host_header() == "127.0.0.1:4000"
    end
  end

  describe "header helpers" do
    test "supports case-insensitive get, put, put_new, delete, and put_headers" do
      req =
        Request.new(
          headers: [
            {"X-Multi", "one"},
            {"x-multi", "two"},
            {"Content-Type", "application/json"}
          ]
        )

      assert Request.get_header(req, "content-type") == "application/json"
      assert Request.get_header(req, "X-MULTI") == "one"
      assert Request.get_header(req, "missing") == nil

      updated = Request.put_header(req, "X-Multi", "replaced")
      assert Request.get_header(updated, "x-multi") == "replaced"

      unchanged = Request.put_new_header(updated, "CONTENT-TYPE", "text/plain")
      assert Request.get_header(unchanged, "content-type") == "application/json"

      added = Request.put_new_header(unchanged, "X-Request-Id", "req_1")
      assert Request.get_header(added, "x-request-id") == "req_1"

      deleted = Request.delete_header(added, "X-REQUEST-ID")
      assert Request.get_header(deleted, "x-request-id") == nil

      multi = Request.put_headers(deleted, [{"Authorization", "Bearer a"}, {"X-Env", "test"}])
      assert Request.get_header(multi, "authorization") == "Bearer a"
      assert Request.get_header(multi, "x-env") == "test"
    end
  end

  describe "private and option helpers" do
    test "reads, updates, merges, and drops private and options entries" do
      req =
        Request.new(max_retries: 2, json: %{a: 1})
        |> Request.put_private(:attempt, 2)

      assert Request.get_private(req, :attempt) == 2
      assert Request.get_private(req, :missing, :fallback) == :fallback

      req =
        req
        |> Request.merge_options(receive_timeout: 5_000, retry: :transient)
        |> Request.put_option(:redirect, true)

      assert Request.get_option(req, :receive_timeout) == 5_000
      assert Request.fetch_option(req, :redirect) == {:ok, true}
      assert Request.fetch_option(req, :unknown) == :error
      assert Request.get_option(req, :unknown, :default) == :default

      trimmed = Request.drop_options(req, [:json, :max_retries])
      assert Request.get_option(trimmed, :json) == nil
      assert Request.get_option(trimmed, :max_retries) == nil
      assert Request.get_option(trimmed, :retry) == :transient
    end
  end

  describe "lifecycle hooks" do
    test "runs before_attempt lists and returns first error" do
      hook1 = fn req -> Request.put_header(req, "x-step", "1") end
      hook2 = fn req -> {:ok, Request.put_header(req, "x-step-2", "2")} end

      req =
        Request.new()
        |> Request.append_before_attempt(hook1)
        |> Request.append_before_attempt(hook2)

      assert {:ok, updated} = Request.run_before_attempt(req)
      assert Request.get_header(updated, "x-step") == "1"
      assert Request.get_header(updated, "x-step-2") == "2"

      failing =
        Request.new(
          before_attempt: [
            fn _req -> {:error, :signing_failed} end,
            fn _req -> flunk("must not run after error") end
          ]
        )

      assert {:error, :signing_failed} = Request.run_before_attempt(failing)
    end

    test "runs post_decode hooks in sequence and halts on error" do
      resp = Response.new(status: 200, body: %{"ok" => true})

      req =
        Request.new()
        |> Request.append_post_decode(fn r -> %{r | private: Map.put(r.private, :a, 1)} end)
        |> Request.append_post_decode(fn r ->
          {:ok, %{r | private: Map.put(r.private, :b, 2)}}
        end)

      assert {:ok, updated_resp} = Request.run_post_decode(req, resp)
      assert updated_resp.private == %{a: 1, b: 2}

      failing_req = Request.new(post_decode: fn _r -> {:error, :invalid_envelope} end)
      assert {:error, :invalid_envelope} = Request.run_post_decode(failing_req, resp)
    end
  end

  test "empty path and query segments preserve the base and replace duplicate keys" do
    for {base, url, path, params} <- [
          {"https://host/api?a=1", "v2?b=2&a=3", "/api/v2", %{"a" => "3", "b" => "2"}},
          {"https://host?", "/v1?x=1", "/v1", %{"x" => "1"}},
          {"https://host/api?x=1", "?", "/api", %{"x" => "1"}}
        ] do
      request = Request.new(base_url: base, url: url, method: "PoSt", params: nil, private: nil)
      assert request.method == :post
      uri = Request.build_uri(request)
      assert uri.path == path
      assert URI.decode_query(uri.query) == params
    end

    assert is_nil(Request.host_header(URI.parse("/relative")))
    assert Request.normalize_headers(%{x_tag: ["a", "b"]}) == [{"x-tag", "a"}, {"x-tag", "b"}]
    assert Request.normalize_headers([nil, {123, "v"}]) == [{"123", "v"}]
    assert Request.normalize_headers(nil) == []
  end

  test "empty hooks do nothing and a returned exception stops subsequent decoding" do
    req = Request.new(before_attempt: [], post_decode: [])
    resp = Response.new()
    assert Request.append_before_attempt(req, nil) == req
    assert Request.append_post_decode(req, nil) == req
    assert {:ok, ^req} = Request.run_before_attempt(req)
    assert {:ok, ^resp} = Request.run_post_decode(req, resp)

    hooks = [
      fn _ -> ArgumentError.exception("bad input") end,
      fn _ -> flunk("ran after error") end
    ]

    assert {:error, %ArgumentError{message: "bad input"}} =
             Request.run_post_decode(%{req | post_decode: hooks}, resp)
  end
end

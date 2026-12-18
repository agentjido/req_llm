defmodule ReqLLM.Providers.Google.CachedContentTest do
  use ExUnit.Case, async: true

  @moduletag provider: :google

  alias ReqLLM.Providers.Google.CachedContent

  describe "create/1" do
    @tag :integration
    test "creates cached content for Google AI Studio" do
      opts = [
        provider: :google,
        model: "gemini-2.5-flash",
        api_key: System.get_env("GOOGLE_API_KEY"),
        contents: [
          %{
            role: "user",
            parts: [
              %{
                text:
                  String.duplicate(
                    "This is test content that needs to be long enough to meet the minimum token requirement. ",
                    100
                  )
              }
            ]
          }
        ],
        system_instruction: "You are a helpful assistant",
        ttl: "600s",
        display_name: "Test Cache"
      ]

      assert {:ok, cache} = CachedContent.create(opts)
      assert cache.name
      assert cache.create_time
      assert cache.expire_time
    end

    @tag :integration
    test "creates cached content for Vertex AI" do
      opts = [
        provider: :google_vertex,
        model: "gemini-2.5-flash",
        service_account_json: System.get_env("GOOGLE_APPLICATION_CREDENTIALS"),
        project_id: System.get_env("GOOGLE_CLOUD_PROJECT"),
        region: "us-central1",
        contents: [
          %{
            role: "user",
            parts: [
              %{
                text:
                  String.duplicate(
                    "This is test content that needs to be long enough to meet the minimum token requirement. ",
                    100
                  )
              }
            ]
          }
        ],
        system_instruction: "You are a helpful assistant",
        ttl: "600s"
      ]

      assert {:ok, cache} = CachedContent.create(opts)
      assert cache.name
      assert String.contains?(cache.name, "cachedContents")
      assert cache.create_time
      assert cache.expire_time
    end

    test "returns error for unsupported provider" do
      opts = [
        provider: :openai,
        model: "gpt-4",
        api_key: "test"
      ]

      assert {:error, message} = CachedContent.create(opts)
      assert message =~ "Unsupported provider"
    end

    test "returns error for Anthropic on Vertex" do
      opts = [
        provider: :google_vertex_anthropic,
        model: "claude-haiku-4-5",
        service_account_json: "test.json",
        project_id: "test"
      ]

      assert {:error, message} = CachedContent.create(opts)
      assert message =~ "only supported for Gemini models"
    end
  end

  describe "cache request failures" do
    @operations [:create, :list, :get, :update, :delete]
    @cache [
      model: "gemini-2.5-flash",
      name: "cachedContents/example",
      ttl: "60s",
      contents: [%{parts: [%{text: "sample"}]}],
      req_http_options: [plug: {Req.Test, __MODULE__}, retry: false]
    ]

    test "each operation reports the HTTP status and provider error" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => "permission denied"})
      end)

      for operation <- @operations do
        opts = [provider: :google, api_key: "test-key"] ++ @cache
        assert {:error, reason} = apply(CachedContent, operation, [opts])
        assert reason =~ "Failed to #{operation} cached content (status 403)"
        assert reason =~ "permission denied"
      end
    end

    test "transport failures do not look like provider rejections" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))

      for operation <- @operations do
        opts = [provider: :google, api_key: "test-key"] ++ @cache
        assert {:error, "Request failed: " <> reason} = apply(CachedContent, operation, [opts])
        assert reason =~ "timeout"
      end
    end

    test "unknown providers and global Vertex caches stop before authentication" do
      for operation <- @operations do
        assert {:error, reason} = apply(CachedContent, operation, [[provider: :unknown]])
        assert reason =~ "Unsupported provider"
        assert reason =~ ":unknown"
      end

      for operation <- [:create, :list] do
        opts =
          [
            provider: :google_vertex,
            region: "global",
            project_id: "test",
            service_account_json: %{}
          ] ++ @cache

        assert {:error, reason} = apply(CachedContent, operation, [opts])
        assert reason =~ "does not support 'global'"
      end
    end

    @tag :capture_log
    test "Vertex reports missing service account fields before sending any request" do
      Req.Test.stub(__MODULE__, fn _ -> flunk("unexpected cache request") end)

      opts =
        [
          provider: :google_vertex,
          project_id: "test",
          service_account_json: %{},
          page_size: 5,
          page_token: "next",
          system_instruction: %{parts: [%{text: "test"}]}
        ] ++ @cache

      for operation <- @operations do
        assert {:error, reason} = apply(CachedContent, operation, [opts])
        assert reason =~ "missing required client_email or private_key"
      end
    end
  end

  describe "base_url and req_http_options" do
    test "create/1 defaults to the Google AI Studio base URL" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "POST"
        assert conn.host == "generativelanguage.googleapis.com"
        assert conn.request_path == "/v1beta/cachedContents"
        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["test-key"]
        assert conn.query_string == ""

        Req.Test.json(conn, %{"name" => "cachedContents/test-cache"})
      end)

      assert {:ok, cache} =
               CachedContent.create(
                 provider: :google,
                 model: "gemini-2.5-flash",
                 api_key: "test-key",
                 contents: [%{role: "user", parts: [%{text: "Content to cache"}]}],
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert cache.name == "cachedContents/test-cache"
    end

    test "create/1 sends the request to a custom base URL" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "POST"
        assert conn.host == "localhost"
        assert conn.port == 9999
        assert conn.request_path == "/custom/v1beta/cachedContents"
        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["test-key"]
        assert conn.query_string == ""

        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)
        assert payload["model"] == "models/gemini-2.5-flash"
        assert [%{"role" => "user"}] = payload["contents"]

        Req.Test.json(conn, %{
          "name" => "cachedContents/test-cache",
          "createTime" => "2025-01-01T00:00:00Z",
          "expireTime" => "2025-01-01T01:00:00Z"
        })
      end)

      assert {:ok, cache} =
               CachedContent.create(
                 provider: :google,
                 model: "gemini-2.5-flash",
                 api_key: "test-key",
                 contents: [%{role: "user", parts: [%{text: "Content to cache"}]}],
                 base_url: "http://localhost:9999/custom/v1beta/",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert cache.name == "cachedContents/test-cache"
      assert cache.create_time == "2025-01-01T00:00:00Z"
      assert cache.expire_time == "2025-01-01T01:00:00Z"
    end

    test "get/1 sends the request to a custom base URL" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "GET"
        assert conn.host == "localhost"
        assert conn.request_path == "/custom/v1beta/cachedContents/abc123"
        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["test-key"]
        assert conn.query_string == ""

        Req.Test.json(conn, %{"name" => "cachedContents/abc123"})
      end)

      assert {:ok, cache} =
               CachedContent.get(
                 provider: :google,
                 name: "cachedContents/abc123",
                 api_key: "test-key",
                 base_url: "http://localhost/custom/v1beta",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert cache.name == "cachedContents/abc123"
    end

    test "list/1 sends the request to a custom base URL" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "GET"
        assert conn.host == "localhost"
        assert conn.request_path == "/custom/v1beta/cachedContents"

        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["test-key"]
        assert URI.decode_query(conn.query_string) == %{"pageSize" => "5", "pageToken" => "next"}

        Req.Test.json(conn, %{"cachedContents" => [%{"name" => "cachedContents/abc123"}]})
      end)

      assert {:ok, %{"cachedContents" => [cache]}} =
               CachedContent.list(
                 provider: :google,
                 api_key: "test-key",
                 page_size: 5,
                 page_token: "next",
                 base_url: "http://localhost/custom/v1beta",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert cache["name"] == "cachedContents/abc123"
    end

    test "update/1 sends the request to a custom base URL" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "PATCH"
        assert conn.host == "localhost"
        assert conn.request_path == "/custom/v1beta/cachedContents/abc123"

        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["test-key"]
        assert URI.decode_query(conn.query_string) == %{"updateMask" => "ttl"}

        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert %{"ttl" => "7200s"} = Jason.decode!(body)

        Req.Test.json(conn, %{"name" => "cachedContents/abc123"})
      end)

      assert {:ok, cache} =
               CachedContent.update(
                 provider: :google,
                 name: "cachedContents/abc123",
                 ttl: "7200s",
                 api_key: "test-key",
                 base_url: "http://localhost/custom/v1beta",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert cache.name == "cachedContents/abc123"
    end

    test "delete/1 sends the request to a custom base URL" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "DELETE"
        assert conn.host == "localhost"
        assert conn.request_path == "/custom/v1beta/cachedContents/abc123"
        assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == ["test-key"]
        assert conn.query_string == ""

        Req.Test.json(conn, %{})
      end)

      assert :ok =
               CachedContent.delete(
                 provider: :google,
                 name: "cachedContents/abc123",
                 api_key: "test-key",
                 base_url: "http://localhost/custom/v1beta",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )
    end
  end

  describe "query authentication opt-out" do
    for operation <- [:create, :list, :get, :update, :delete] do
      parameter_assertions =
        case operation do
          :list ->
            quote do
              assert var!(params)["pageSize"] == "5"
              assert var!(params)["pageToken"] == "next"
            end

          :update ->
            quote do
              assert var!(params)["updateMask"] == "ttl"
            end

          _other ->
            quote do
              :ok
            end
        end

      operation_assertion =
        if operation == :delete do
          quote do
            assert :ok = CachedContent.delete(var!(opts))
          end
        else
          quote do
            assert {:ok, _response} =
                     apply(CachedContent, unquote(operation), [var!(opts)])
          end
        end

      test "#{operation}/1 accepts google_auth_header: false" do
        Req.Test.stub(__MODULE__, fn conn ->
          assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == []
          params = URI.decode_query(conn.query_string)
          assert params["key"] == "test-key"

          unquote(parameter_assertions)

          Req.Test.json(conn, %{"name" => "cachedContents/test-cache"})
        end)

        opts = [
          provider: :google,
          api_key: "test-key",
          google_auth_header: false,
          model: "gemini-2.5-flash",
          contents: [%{role: "user", parts: [%{text: "Content to cache"}]}],
          name: "cachedContents/test-cache",
          ttl: "7200s",
          page_size: 5,
          page_token: "next",
          req_http_options: [plug: {Req.Test, __MODULE__}]
        ]

        unquote(operation_assertion)
      end
    end
  end

  describe "cached_content parameter in requests" do
    test "Google provider schema accepts cached_content option" do
      # Verify the provider schema accepts cached_content
      assert :cached_content in ReqLLM.Providers.Google.supported_provider_options()
    end
  end
end

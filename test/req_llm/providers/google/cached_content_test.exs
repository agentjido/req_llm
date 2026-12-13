defmodule ReqLLM.Providers.Google.CachedContentTest do
  use ExUnit.Case, async: true

  @moduletag provider: :google

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Providers.Google.CachedContent
  alias ReqLLM.Test.Helpers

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

  describe "base_url and http_options" do
    test "create/1 defaults to the Google AI Studio base URL" do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert req.method == :post
        assert uri.host == "generativelanguage.googleapis.com"
        assert uri.path == "/v1beta/cachedContents"
        assert Request.get_header(req, "x-goog-api-key") == "test-key"
        assert uri.query == nil

        HTTPTest.json(%{"name" => "cachedContents/test-cache"})
      end)

      assert {:ok, cache} =
               CachedContent.create(
                 provider: :google,
                 model: "gemini-2.5-flash",
                 api_key: "test-key",
                 contents: [%{role: "user", parts: [%{text: "Content to cache"}]}],
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert cache.name == "cachedContents/test-cache"
    end

    test "create/1 sends the request to a custom base URL" do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert req.method == :post
        assert uri.host == "localhost"
        assert uri.port == 9999
        assert uri.path == "/custom/v1beta/cachedContents"
        assert Request.get_header(req, "x-goog-api-key") == "test-key"
        assert uri.query == nil

        payload = Helpers.decoded_request_body(req)
        assert payload["model"] == "models/gemini-2.5-flash"
        assert [%{"role" => "user"}] = payload["contents"]

        HTTPTest.json(%{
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
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert cache.name == "cachedContents/test-cache"
      assert cache.create_time == "2025-01-01T00:00:00Z"
      assert cache.expire_time == "2025-01-01T01:00:00Z"
    end

    test "get/1 sends the request to a custom base URL" do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert req.method == :get
        assert uri.host == "localhost"
        assert uri.path == "/custom/v1beta/cachedContents/abc123"
        assert Request.get_header(req, "x-goog-api-key") == "test-key"
        assert uri.query == nil

        HTTPTest.json(%{"name" => "cachedContents/abc123"})
      end)

      assert {:ok, cache} =
               CachedContent.get(
                 provider: :google,
                 name: "cachedContents/abc123",
                 api_key: "test-key",
                 base_url: "http://localhost/custom/v1beta",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert cache.name == "cachedContents/abc123"
    end

    test "list/1 sends the request to a custom base URL" do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert req.method == :get
        assert uri.host == "localhost"
        assert uri.path == "/custom/v1beta/cachedContents"

        assert Request.get_header(req, "x-goog-api-key") == "test-key"
        assert URI.decode_query(uri.query || "") == %{"pageSize" => "5", "pageToken" => "next"}

        HTTPTest.json(%{"cachedContents" => [%{"name" => "cachedContents/abc123"}]})
      end)

      assert {:ok, %{"cachedContents" => [cache]}} =
               CachedContent.list(
                 provider: :google,
                 api_key: "test-key",
                 page_size: 5,
                 page_token: "next",
                 base_url: "http://localhost/custom/v1beta",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert cache["name"] == "cachedContents/abc123"
    end

    test "update/1 sends the request to a custom base URL" do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert req.method == :patch
        assert uri.host == "localhost"
        assert uri.path == "/custom/v1beta/cachedContents/abc123"

        assert Request.get_header(req, "x-goog-api-key") == "test-key"
        assert URI.decode_query(uri.query || "") == %{"updateMask" => "ttl"}

        assert %{"ttl" => "7200s"} = Helpers.decoded_request_body(req)

        HTTPTest.json(%{"name" => "cachedContents/abc123"})
      end)

      assert {:ok, cache} =
               CachedContent.update(
                 provider: :google,
                 name: "cachedContents/abc123",
                 ttl: "7200s",
                 api_key: "test-key",
                 base_url: "http://localhost/custom/v1beta",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert cache.name == "cachedContents/abc123"
    end

    test "delete/1 sends the request to a custom base URL" do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert req.method == :delete
        assert uri.host == "localhost"
        assert uri.path == "/custom/v1beta/cachedContents/abc123"
        assert Request.get_header(req, "x-goog-api-key") == "test-key"
        assert uri.query == nil

        HTTPTest.json(%{})
      end)

      assert :ok =
               CachedContent.delete(
                 provider: :google,
                 name: "cachedContents/abc123",
                 api_key: "test-key",
                 base_url: "http://localhost/custom/v1beta",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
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
        HTTPTest.stub(__MODULE__, fn req ->
          assert Request.get_header(req, "x-goog-api-key") == nil
          params = URI.decode_query(Request.build_uri(req).query || "")
          assert params["key"] == "test-key"

          unquote(parameter_assertions)

          HTTPTest.json(%{"name" => "cachedContents/test-cache"})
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
          http_options: [adapter: {HTTPTest, __MODULE__}]
        ]

        unquote(operation_assertion)
      end
    end
  end

  describe "cached_content parameter in requests" do
    test "Google provider schema accepts cached_content option" do
      assert :cached_content in ReqLLM.Providers.Google.supported_provider_options()
    end
  end

  test "Vertex cache operations reject global regions and stop on invalid service credentials" do
    opts = [
      provider: :google_vertex,
      project_id: "example",
      model: "gemini",
      service_account_json: "{",
      contents: [],
      name: "projects/example/locations/us-central1/cachedContents/x"
    ]

    for call <- [&CachedContent.list/1, &CachedContent.create/1] do
      assert {:error, message} = call.([region: "global"] ++ opts)
      assert message =~ "global"

      assert {:error, "Invalid service account" <> _} =
               call.([system_instruction: "Summarize"] ++ opts)
    end

    assert {:error, "Invalid service account" <> _} = CachedContent.get(opts)

    assert_raise KeyError, fn ->
      CachedContent.get(Keyword.delete(opts, :service_account_json))
    end

    for call <- [&CachedContent.list/1, &CachedContent.delete/1],
        do: assert({:error, "Unsupported provider" <> _} = call.(provider: :other))
  end
end

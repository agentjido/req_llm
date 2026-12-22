defmodule ReqLLM.Providers.Google.CachedContentVertexTest do
  use ExUnit.Case, async: false

  @moduletag provider: :google_vertex

  alias ReqLLM.Providers.Google.CachedContent

  @cache_name "projects/my-project/locations/europe-west4/cachedContents/cache-1"

  setup_all do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, private_key)])

    %{
      service_account: %{
        "type" => "service_account",
        "client_email" => "svc@my-project.iam.gserviceaccount.com",
        "private_key" => pem
      }
    }
  end

  setup %{service_account: service_account} do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)

    token_plug = fn conn ->
      Req.Test.json(conn, %{"access_token" => "vertex-token", "expires_in" => 3600})
    end

    Req.default_options(Keyword.merge(defaults, plug: token_plug, retry: false))

    %{base: [provider: :google_vertex, service_account_json: service_account]}
  end

  describe "successful Vertex AI operations" do
    test "create/1 posts to the regional endpoint with the full publisher model path",
         %{base: base} do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        send(
          parent,
          {:request, conn.method, conn.host, conn.request_path, conn.req_headers, body}
        )

        Req.Test.json(conn, %{
          "name" => @cache_name,
          "createTime" => "2026-01-01T00:00:00Z",
          "updateTime" => "2026-01-01T00:00:00Z",
          "expireTime" => "2026-01-01T01:00:00Z",
          "usageMetadata" => %{"totalTokenCount" => 2048}
        })
      end

      assert {:ok, cache} =
               CachedContent.create(
                 base ++
                   [
                     project_id: "my-project",
                     region: "europe-west4",
                     model: "gemini-2.5-flash",
                     contents: [%{role: "user", parts: [%{text: "doc"}]}],
                     system_instruction: "Answer from the document",
                     display_name: "Docs",
                     ttl: "600s",
                     req_http_options: [plug: plug]
                   ]
               )

      assert cache.name == @cache_name
      assert cache.expire_time == "2026-01-01T01:00:00Z"
      assert cache.usage_metadata == %{"totalTokenCount" => 2048}

      assert_received {:request, "POST", "europe-west4-aiplatform.googleapis.com", path, headers,
                       body}

      assert path == "/v1/projects/my-project/locations/europe-west4/cachedContents"
      assert {"authorization", "Bearer vertex-token"} in headers

      assert Jason.decode!(body) == %{
               "model" =>
                 "projects/my-project/locations/europe-west4/publishers/google/models/gemini-2.5-flash",
               "contents" => [%{"role" => "user", "parts" => [%{"text" => "doc"}]}],
               "systemInstruction" => %{"parts" => [%{"text" => "Answer from the document"}]},
               "displayName" => "Docs",
               "ttl" => "600s"
             }
    end

    test "list/1 queries the default region with paging parameters", %{base: base} do
      parent = self()

      plug = fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        send(parent, {:request, conn.method, conn.host, conn.request_path, conn.query_params})
        Req.Test.json(conn, %{"cachedContents" => [%{"name" => @cache_name}]})
      end

      assert {:ok, %{"cachedContents" => [%{"name" => @cache_name}]}} =
               CachedContent.list(
                 base ++
                   [
                     project_id: "my-project",
                     page_size: 5,
                     page_token: "next",
                     req_http_options: [plug: plug]
                   ]
               )

      assert_received {:request, "GET", "us-central1-aiplatform.googleapis.com",
                       "/v1/projects/my-project/locations/us-central1/cachedContents", params}

      assert params == %{"pageSize" => "5", "pageToken" => "next"}
    end

    test "get/1, update/1 and delete/1 address the full resource name on the global host",
         %{base: base} do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        conn = Plug.Conn.fetch_query_params(conn)

        send(
          parent,
          {:request, conn.method, conn.host, conn.request_path, conn.query_params, body}
        )

        Req.Test.json(conn, %{"name" => @cache_name, "expireTime" => "later"})
      end

      opts = base ++ [name: @cache_name, req_http_options: [plug: plug]]

      assert {:ok, %{name: @cache_name, expire_time: "later"}} = CachedContent.get(opts)

      assert_received {:request, "GET", "aiplatform.googleapis.com", "/v1/" <> @cache_name, _, ""}

      assert {:ok, %{name: @cache_name}} = CachedContent.update(opts ++ [ttl: "7200s"])

      assert_received {:request, "PATCH", "aiplatform.googleapis.com", "/v1/" <> @cache_name,
                       %{"updateMask" => "ttl"}, body}

      assert Jason.decode!(body) == %{"ttl" => "7200s"}

      assert :ok = CachedContent.delete(opts)

      assert_received {:request, "DELETE", "aiplatform.googleapis.com", "/v1/" <> @cache_name, _,
                       _}
    end
  end

  describe "Vertex AI failures" do
    test "each operation reports the HTTP status and provider error", %{base: base} do
      plug = fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "cache not found"})
      end

      opts =
        base ++
          [
            project_id: "my-project",
            model: "gemini-2.5-flash",
            name: @cache_name,
            ttl: "60s",
            contents: [%{parts: [%{text: "sample"}]}],
            req_http_options: [plug: plug]
          ]

      for operation <- [:create, :list, :get, :update, :delete] do
        assert {:error, reason} = apply(CachedContent, operation, [opts])
        assert reason =~ "Failed to #{operation} cached content (status 404)"
        assert reason =~ "cache not found"
      end
    end

    test "each operation reports transport failures as request failures", %{base: base} do
      plug = fn conn -> Req.Test.transport_error(conn, :timeout) end

      opts =
        base ++
          [
            project_id: "my-project",
            model: "gemini-2.5-flash",
            name: @cache_name,
            ttl: "60s",
            contents: [%{parts: [%{text: "sample"}]}],
            req_http_options: [plug: plug, retry: false]
          ]

      for operation <- [:create, :list, :get, :update, :delete] do
        assert {:error, "Request failed: " <> reason} = apply(CachedContent, operation, [opts])
        assert reason =~ "timeout"
      end
    end

    test "list/1 rejects the global region before authenticating", %{base: base} do
      assert {:error, reason} =
               CachedContent.list(base ++ [project_id: "my-project", region: "global"])

      assert reason =~ "does not support 'global' region"
    end
  end
end

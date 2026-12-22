defmodule ReqLLM.Providers.GoogleVertex.ServiceAccountRequestsTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Providers.GoogleVertex
  alias ReqLLM.Providers.GoogleVertex.TokenCache
  alias ReqLLM.StreamChunk

  @env_vars ["GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_REGION"]

  setup_all do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, private_key)])

    %{
      service_account: %{
        "type" => "service_account",
        "client_email" => "vertex-requests@project.iam.gserviceaccount.com",
        "private_key" => pem
      }
    }
  end

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)
    TokenCache.clear_all()
    on_exit(fn -> TokenCache.clear_all() end)

    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    %{defaults: defaults}
  end

  describe "service account authentication" do
    test "generate_text exchanges the service account for a bearer token on the request",
         %{service_account: service_account, defaults: defaults} do
      stub_token(defaults, 200, %{"access_token" => "vertex-sa-token", "expires_in" => 3600})
      parent = self()

      vertex_plug = fn conn ->
        send(parent, {:vertex_request, conn.host, conn.request_path, conn.req_headers})

        Req.Test.json(conn, %{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [%{"text" => "Hello"}]},
              "finishReason" => "STOP"
            }
          ]
        })
      end

      assert {:ok, response} =
               ReqLLM.generate_text("google_vertex:gemini-2.5-flash", "Hi",
                 provider_options: [
                   service_account_json: service_account,
                   project_id: "proj",
                   region: "us-east5"
                 ],
                 req_http_options: [plug: vertex_plug]
               )

      assert ReqLLM.Response.text(response) == "Hello"
      assert_received {:vertex_request, "us-east5-aiplatform.googleapis.com", path, headers}

      assert path ==
               "/v1/projects/proj/locations/us-east5/publishers/google/models/gemini-2.5-flash:generateContent"

      assert {"authorization", "Bearer vertex-sa-token"} in headers
    end

    test "attach_stream signs the Finch request with the service account token",
         %{service_account: service_account, defaults: defaults} do
      stub_token(defaults, 200, %{"access_token" => "stream-sa-token"})

      assert {:ok, %Finch.Request{} = request} =
               GoogleVertex.attach_stream(
                 ReqLLM.model!("google_vertex:gemini-2.5-flash"),
                 Context.new([Context.user("Hi")]),
                 [
                   provider_options: [
                     service_account_json: service_account,
                     project_id: "proj",
                     region: "global"
                   ]
                 ],
                 nil
               )

      assert {"Authorization", "Bearer stream-sa-token"} in request.headers
      assert request.host == "aiplatform.googleapis.com"
      assert request.path =~ ":streamGenerateContent"
    end

    test "attach_stream reports a rejected service account as a request error",
         %{service_account: service_account, defaults: defaults} do
      stub_token(defaults, 401, %{"error" => "invalid_grant"})

      assert {:error, %ReqLLM.Error.API.Request{reason: reason}} =
               GoogleVertex.attach_stream(
                 ReqLLM.model!("google_vertex:gemini-2.5-flash"),
                 Context.new([Context.user("Hi")]),
                 [provider_options: [service_account_json: service_account, project_id: "proj"]],
                 nil
               )

      assert reason =~ "Failed to get GCP access token"
      assert reason =~ "Token exchange failed with status 401"
    end

    test "a rejected service account fails the non-streaming request before it is sent",
         %{service_account: service_account, defaults: defaults} do
      stub_token(defaults, 401, %{"error" => "invalid_grant"})
      parent = self()

      vertex_plug = fn conn ->
        send(parent, :vertex_request_sent)
        Req.Test.json(conn, %{})
      end

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, "google_vertex:gemini-2.5-flash", "Hi",
          provider_options: [service_account_json: service_account, project_id: "proj"],
          req_http_options: [plug: vertex_plug, retry: false]
        )

      error = assert_raise RuntimeError, fn -> Req.request!(request) end
      assert error.message =~ "Failed to get GCP access token"
      refute_received :vertex_request_sent
    end
  end

  describe "attach_stream failures" do
    test "invalid options are returned as a request error instead of raising" do
      assert {:error, %ReqLLM.Error.API.Request{reason: reason}} =
               GoogleVertex.attach_stream(
                 ReqLLM.model!("google_vertex:gemini-2.5-flash"),
                 Context.new([Context.user("Hi")]),
                 [access_token: "token", project_id: "proj", temperature: "hot"],
                 nil
               )

      assert reason =~ "Failed to build Vertex stream request"
      assert reason =~ "temperature"
    end
  end

  describe "stream decoding by model family" do
    test "Claude events decode with Anthropic's SSE format" do
      model = ReqLLM.model!("google_vertex:claude-haiku-4-5@20251001")

      event = %{
        data: %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => "Hi"}
        }
      }

      assert [%StreamChunk{type: :content, text: "Hi"}] =
               GoogleVertex.decode_stream_event(event, model)

      assert {[], _state} =
               GoogleVertex.flush_stream_state(model, GoogleVertex.init_stream_state(model))
    end

    test "Gemini events decode statelessly when a state is threaded through" do
      model = ReqLLM.model!("google_vertex:gemini-2.5-flash")

      event = %{
        data: %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "Hello"}]}}]}
      }

      assert {[%StreamChunk{type: :content, text: "Hello"}], :unchanged} =
               GoogleVertex.decode_stream_event(event, model, :unchanged)
    end
  end

  describe "credential_missing?/1" do
    test "recognizes only the missing Google Cloud credentials error" do
      assert GoogleVertex.credential_missing?(
               ArgumentError.exception("Google Cloud credentials required for Vertex AI")
             )

      refute GoogleVertex.credential_missing?(ArgumentError.exception("project ID required"))
      refute GoogleVertex.credential_missing?(RuntimeError.exception("boom"))
    end
  end

  defp stub_token(defaults, status, body) do
    plug = fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end

    Req.default_options(Keyword.merge(defaults, plug: plug, retry: false))
  end
end

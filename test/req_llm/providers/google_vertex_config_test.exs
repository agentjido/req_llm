defmodule ReqLLM.Providers.GoogleVertex.ConfigTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.GoogleVertex

  @env_vars [
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_CLOUD_PROJECT",
    "GOOGLE_CLOUD_REGION"
  ]

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)

    app_config = Application.get_env(:req_llm, :google_vertex)
    Application.delete_env(:req_llm, :google_vertex)

    on_exit(fn -> restore_application_env(app_config) end)

    :ok
  end

  describe "application config credentials" do
    test "uses keyword config for chat request credentials" do
      Application.put_env(:req_llm, :google_vertex,
        service_account_json: "/tmp/config-service-account.json",
        project_id: "config-project",
        region: "us-central1"
      )

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context_fixture(), [])

      url = Request.build_url(request)
      creds = Request.get_private(request, :gcp_credentials)

      assert url =~ "us-central1-aiplatform.googleapis.com"
      assert url =~ "projects/config-project"
      assert creds[:service_account_json] == "/tmp/config-service-account.json"
    end

    test "uses map config for streaming access token credentials" do
      Application.put_env(:req_llm, :google_vertex, %{
        "access_token" => "config-token",
        "project_id" => "map-project",
        "region" => "europe-west4"
      })

      model = ReqLLM.Test.ModelFixtures.vertex_openai("zai-org/glm-4.7-maas", "glm")

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, model, context_fixture(), stream: true)

      {:ok, signed_request} = Request.run_before_attempt(request)
      uri = Request.build_uri(signed_request)

      assert uri.path =~ "projects/map-project"
      assert uri.path =~ "locations/europe-west4"
      assert Request.get_header(signed_request, "authorization") == "Bearer config-token"
    end

    test "request options override application config" do
      Application.put_env(:req_llm, :google_vertex,
        access_token: "config-token",
        project_id: "config-project",
        region: "global"
      )

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      opts = [
        access_token: "request-token",
        project_id: "request-project",
        region: "us-central1"
      ]

      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context_fixture(), opts)

      url = Request.build_url(request)
      creds = Request.get_private(request, :gcp_credentials)

      assert url =~ "us-central1-aiplatform.googleapis.com"
      assert url =~ "projects/request-project"
      assert creds[:access_token] == "request-token"
    end

    test "application config overrides environment credentials" do
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", "/tmp/env-service-account.json")
      System.put_env("GOOGLE_CLOUD_PROJECT", "env-project")
      System.put_env("GOOGLE_CLOUD_REGION", "asia-northeast1")

      Application.put_env(:req_llm, :google_vertex,
        service_account_json: "/tmp/config-service-account.json",
        project_id: "config-project",
        region: "us-central1"
      )

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context_fixture(), [])

      url = Request.build_url(request)
      creds = Request.get_private(request, :gcp_credentials)

      assert url =~ "us-central1-aiplatform.googleapis.com"
      assert url =~ "projects/config-project"
      assert creds[:service_account_json] == "/tmp/config-service-account.json"
      assert match?({:service_account, "/tmp/config-service-account.json"}, creds[:auth_source])
    end

    test "uses ADC auth source when only project configuration is present" do
      System.put_env("GOOGLE_CLOUD_PROJECT", "env-project")
      System.put_env("GOOGLE_CLOUD_REGION", "europe-west4")

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context_fixture(), [])

      url = Request.build_url(request)
      creds = Request.get_private(request, :gcp_credentials)

      assert url =~ "europe-west4-aiplatform.googleapis.com"
      assert url =~ "projects/env-project"
      assert creds[:service_account_json] == nil
      assert creds[:auth_source] == :adc
    end

    test "treats GOOGLE_APPLICATION_CREDENTIALS as ADC instead of service_account_json" do
      System.put_env(
        "GOOGLE_APPLICATION_CREDENTIALS",
        "/tmp/application-default-credentials.json"
      )

      System.put_env("GOOGLE_CLOUD_PROJECT", "env-project")

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context_fixture(), [])

      creds = Request.get_private(request, :gcp_credentials)

      assert creds[:service_account_json] == nil
      assert creds[:auth_source] == :adc
    end

    test "treats empty GOOGLE_CLOUD_REGION as unset and falls back to global" do
      System.put_env("GOOGLE_CLOUD_PROJECT", "env-project")
      System.put_env("GOOGLE_CLOUD_REGION", "")

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context_fixture(), [])

      creds = Request.get_private(request, :gcp_credentials)

      assert creds[:region] == "global"
    end

    test "treats empty GOOGLE_CLOUD_PROJECT as missing and raises" do
      System.put_env("GOOGLE_CLOUD_PROJECT", "")

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      assert_raise ArgumentError, ~r/project ID required/, fn ->
        GoogleVertex.prepare_request(:chat, model, context_fixture(), [])
      end
    end

    test "treats empty access_token and service_account_json as ADC" do
      System.put_env("GOOGLE_CLOUD_PROJECT", "env-project")

      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, model, context_fixture(),
          provider_options: [access_token: "", service_account_json: ""]
        )

      creds = Request.get_private(request, :gcp_credentials)

      assert creds[:access_token] == nil
      assert creds[:service_account_json] == nil
      assert creds[:auth_source] == :adc
    end
  end

  describe "endpoint host selection by region" do
    test "global region uses the global endpoint host" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, model, context_fixture(),
          project_id: "config-project",
          region: "global"
        )

      url = Request.build_url(request)

      assert url =~ "https://aiplatform.googleapis.com"
      assert url =~ "locations/global"
    end

    test "us multi-region uses the REP host" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, model, context_fixture(),
          project_id: "config-project",
          region: "us"
        )

      url = Request.build_url(request)

      assert url =~ "https://aiplatform.us.rep.googleapis.com"
      assert url =~ "locations/us/"
    end

    test "eu multi-region uses the REP host" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, model, context_fixture(),
          project_id: "config-project",
          region: "eu"
        )

      url = Request.build_url(request)

      assert url =~ "https://aiplatform.eu.rep.googleapis.com"
      assert url =~ "locations/eu/"
    end

    test "a specific region still uses the regional host" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")

      {:ok, request} =
        GoogleVertex.prepare_request(:chat, model, context_fixture(),
          project_id: "config-project",
          region: "us-east5"
        )

      url = Request.build_url(request)

      assert url =~ "https://us-east5-aiplatform.googleapis.com"
      assert url =~ "locations/us-east5/"
    end
  end

  defp context_fixture do
    Context.new([Context.user("Hello")])
  end

  defp restore_application_env(nil), do: Application.delete_env(:req_llm, :google_vertex)
  defp restore_application_env(value), do: Application.put_env(:req_llm, :google_vertex, value)
end

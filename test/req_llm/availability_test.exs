defmodule ReqLLM.AvailabilityTest do
  use ExUnit.Case, async: false

  alias ReqLLM.TestSupport.ApplicationConfig

  @env_vars [
    "ANTHROPIC_API_KEY",
    "AWS_ACCESS_KEY_ID",
    "AWS_BEARER_TOKEN_BEDROCK",
    "AWS_SECRET_ACCESS_KEY",
    "AZURE_API_KEY",
    "AZURE_BASE_URL",
    "AZURE_OPENAI_API_KEY",
    "AZURE_OPENAI_BASE_URL",
    "CEREBRAS_API_KEY",
    "DEEPSEEK_API_KEY",
    "DASHSCOPE_API_KEY",
    "ELEVENLABS_API_KEY",
    "CLOUDSDK_CONFIG",
    "GAE_ENV",
    "GCE_METADATA_HOST",
    "GOOGLE_API_KEY",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_APPLICATION_CREDENTIALS_JSON",
    "GOOGLE_CLOUD_PROJECT",
    "K_SERVICE",
    "GROQ_API_KEY",
    "OPENROUTER_API_KEY",
    "OPENAI_API_KEY",
    "VENICE_API_KEY",
    "XAI_API_KEY",
    "ZAI_API_KEY",
    "ZENMUX_API_KEY"
  ]

  @app_keys [
    :anthropic_api_key,
    :azure_api_key,
    :cerebras_api_key,
    :deepseek_api_key,
    :elevenlabs_api_key,
    :google_api_key,
    :google_vertex,
    :groq_api_key,
    :openai_api_key,
    :openrouter_api_key,
    :venice_api_key,
    :xai_api_key,
    :zai_api_key,
    :zenmux_api_key
  ]

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)

    app_snapshot = Map.new(@app_keys, &{&1, Application.get_env(:req_llm, &1)})
    azure_snapshot = Application.get_env(:req_llm, :azure)

    Enum.each(@app_keys, &Application.delete_env(:req_llm, &1))
    Application.delete_env(:req_llm, :azure)

    on_exit(fn ->
      Enum.each(app_snapshot, fn
        {key, nil} -> Application.delete_env(:req_llm, key)
        {key, value} -> Application.put_env(:req_llm, key, value)
      end)

      restore_application_env(:azure, azure_snapshot)
    end)

    :ok
  end

  describe "available_models/1" do
    test "returns models only for configured providers" do
      System.put_env("OPENAI_API_KEY", "openai-test-key")
      System.put_env("ANTHROPIC_API_KEY", "anthropic-test-key")

      models = ReqLLM.available_models()

      assert "openai:gpt-4o" in models
      assert "anthropic:claude-haiku-4-5-20251001" in models
      refute Enum.any?(models, &String.starts_with?(&1, "groq:"))
    end

    test "resolves provider strings before checking credentials and applying filters" do
      System.put_env("OPENAI_API_KEY", "openai-test-key")
      System.put_env("ANTHROPIC_API_KEY", "anthropic-test-key")

      models = ReqLLM.available_models(scope: "openai", require: [embeddings: true])
      assert models == ReqLLM.available_models(scope: :openai, require: [embeddings: true])
      assert "openai:text-embedding-3-small" in models
      assert Enum.all?(models, &String.starts_with?(&1, "openai:"))
    end

    test "unknown or invalid scopes return no models and never create atoms" do
      System.put_env("OPENAI_API_KEY", "openai-test-key")
      unknown = "no_provider_#{System.unique_integer([:positive])}_missing"

      for scope <- [unknown, "", [], 42, "all"] do
        assert ReqLLM.available_models(scope: scope) == []
      end

      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
    end

    test "forwards capability filters to model selection" do
      System.put_env("OPENAI_API_KEY", "openai-test-key")

      models = ReqLLM.available_models(scope: :openai, require: [embeddings: true])

      assert "openai:text-embedding-3-small" in models
      refute "openai:gpt-4o" in models
    end

    test "accepts oauth provider options for scoped discovery" do
      models =
        ReqLLM.available_models(
          scope: :openai,
          provider_options: [auth_mode: :oauth, access_token: "oauth-access-token"]
        )

      assert "openai:gpt-4o" in models
    end

    test "requires project configuration for google vertex discovery" do
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", "/tmp/service-account.json")

      assert ReqLLM.available_models(scope: :google_vertex) == []

      System.put_env("GOOGLE_CLOUD_PROJECT", "test-project")

      models = ReqLLM.available_models(scope: :google_vertex)

      assert Enum.any?(models, &String.starts_with?(&1, "google_vertex:"))
    end

    test "requires some google credential source even when project is set" do
      # Point the well-known ADC lookup at an empty directory so a real
      # ~/.config/gcloud file on the host cannot leak into the test.
      empty_config_dir =
        Path.join(System.tmp_dir!(), "req_llm_no_adc_#{System.unique_integer([:positive])}")

      File.mkdir_p!(empty_config_dir)
      System.put_env("CLOUDSDK_CONFIG", empty_config_dir)
      System.put_env("GOOGLE_CLOUD_PROJECT", "test-project")

      assert ReqLLM.available_models(scope: :google_vertex) == []
    end

    test "detects google vertex via GOOGLE_APPLICATION_CREDENTIALS_JSON" do
      empty_config_dir =
        Path.join(System.tmp_dir!(), "req_llm_no_adc_#{System.unique_integer([:positive])}")

      File.mkdir_p!(empty_config_dir)
      System.put_env("CLOUDSDK_CONFIG", empty_config_dir)
      System.put_env("GOOGLE_CLOUD_PROJECT", "test-project")
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", ~s({"type":"authorized_user"}))

      models = ReqLLM.available_models(scope: :google_vertex)

      assert Enum.any?(models, &String.starts_with?(&1, "google_vertex:"))
    end

    test "detects google vertex via the well-known gcloud ADC file" do
      config_dir =
        Path.join(System.tmp_dir!(), "req_llm_adc_#{System.unique_integer([:positive])}")

      File.mkdir_p!(config_dir)

      File.write!(
        Path.join(config_dir, "application_default_credentials.json"),
        ~s({"type":"authorized_user"})
      )

      System.put_env("CLOUDSDK_CONFIG", config_dir)
      System.put_env("GOOGLE_CLOUD_PROJECT", "test-project")

      models = ReqLLM.available_models(scope: :google_vertex)

      assert Enum.any?(models, &String.starts_with?(&1, "google_vertex:"))
    end

    test "detects google vertex keyword application config" do
      Application.put_env(:req_llm, :google_vertex,
        service_account_json: "/tmp/service-account.json",
        project_id: "test-project"
      )

      models = ReqLLM.available_models(scope: :google_vertex)

      assert Enum.any?(models, &String.starts_with?(&1, "google_vertex:"))
    end

    test "detects google vertex map application config" do
      Application.put_env(:req_llm, :google_vertex, %{
        "access_token" => "test-token",
        "project_id" => "test-project"
      })

      models = ReqLLM.available_models(scope: :google_vertex)

      assert Enum.any?(models, &String.starts_with?(&1, "google_vertex:"))
    end

    test "detects Bedrock bearer token credentials" do
      System.put_env("AWS_BEARER_TOKEN_BEDROCK", "bedrock-token")

      models = ReqLLM.available_models(scope: :amazon_bedrock)

      assert Enum.any?(models, &String.starts_with?(&1, "amazon_bedrock:"))
    end

    test "requires both azure key and base url" do
      System.put_env("AZURE_OPENAI_API_KEY", "azure-test-key")

      assert ReqLLM.available_models(scope: :azure) == []

      System.put_env("AZURE_OPENAI_BASE_URL", "https://example.openai.azure.com")

      models = ReqLLM.available_models(scope: :azure)

      assert Enum.any?(models, &String.starts_with?(&1, "azure:"))
    end
  end

  describe "available_models/1 credential options" do
    setup do
      ReqLLM.Test.Env.isolate!(["REQ_LLM_OAUTH_FILE", "REQ_LLM_AUTH_FILE"])
      ApplicationConfig.put_env(oauth_file: nil, auth_file: nil, google_vertex: [])
      :ok
    end

    test "reads Bedrock credentials from options and requires a complete key pair" do
      assert ReqLLM.available_models(scope: :amazon_bedrock, access_key_id: "AKIA") == []

      for opts <- [
            [access_key_id: "AKIA", secret_access_key: "secret"],
            [provider_options: [api_key: "bedrock-token"]]
          ] do
        models = ReqLLM.available_models([scope: :amazon_bedrock] ++ opts)
        assert models != []
        assert Enum.all?(models, &String.starts_with?(&1, "amazon_bedrock:"))
      end
    end

    test "reads Azure credentials from top-level and map provider options" do
      models =
        ReqLLM.available_models(
          scope: :azure,
          api_key: "azure-test-key",
          provider_options: %{"base_url" => "https://example.openai.azure.com"}
        )

      assert Enum.any?(models, &String.starts_with?(&1, "azure:"))

      assert ReqLLM.available_models(
               scope: :azure,
               api_key: "azure-test-key",
               provider_options: :invalid
             ) == []
    end

    test "reads Vertex project and credentials from options over invalid app config" do
      ApplicationConfig.put_env(google_vertex: "invalid")

      models =
        ReqLLM.available_models(
          scope: :google_vertex,
          project_id: "test-project",
          service_account_json: "/tmp/service-account.json"
        )

      assert Enum.any?(models, &String.starts_with?(&1, "google_vertex:"))
    end

    test "applies the provider default auth mode unless provider options set one" do
      assert ReqLLM.available_models(
               scope: :anthropic,
               provider_options: %{access_token: "oauth-access-token"}
             ) == []

      assert ReqLLM.available_models(scope: :anthropic, provider_options: :invalid) == []

      models =
        ReqLLM.available_models(
          scope: :anthropic,
          provider_options: %{"auth_mode" => "oauth", access_token: "oauth-access-token"}
        )

      assert models != []
      assert Enum.all?(models, &String.starts_with?(&1, "anthropic:"))
    end
  end

  defp restore_application_env(key, nil), do: Application.delete_env(:req_llm, key)
  defp restore_application_env(key, value), do: Application.put_env(:req_llm, key, value)
end

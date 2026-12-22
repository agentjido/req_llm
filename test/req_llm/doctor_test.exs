defmodule ReqLLM.DoctorTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Doctor
  alias ReqLLM.Test.ProviderRegistration
  alias ReqLLM.TestSupport.ApplicationConfig

  defmodule UnknownCredentialProvider do
    use ReqLLM.Provider, id: :doctor_unknown_probe, default_base_url: "https://probe.example"
  end

  defmodule OAuthDefaultProvider do
    use ReqLLM.Provider, id: :doctor_oauth_probe, default_base_url: "https://probe.example"

    @provider_schema [auth_mode: [type: {:in, [:api_key, :oauth]}, default: :oauth]]
  end

  setup do
    original_finch = Application.get_env(:req_llm, :finch)
    original_llm_db_load_dotenv = Application.get_env(:llm_db, :load_dotenv)
    original_oauth_file = Application.get_env(:req_llm, :oauth_file)
    original_auth_file = Application.get_env(:req_llm, :auth_file)
    original_openai_key = Application.get_env(:req_llm, :openai_api_key)
    original_openai_env = System.get_env("OPENAI_API_KEY")
    original_xai_key = Application.get_env(:req_llm, :xai_api_key)
    original_xai_env = System.get_env("XAI_API_KEY")

    on_exit(fn ->
      restore_app_env(:req_llm, :finch, original_finch)
      restore_app_env(:llm_db, :load_dotenv, original_llm_db_load_dotenv)
      restore_app_env(:req_llm, :oauth_file, original_oauth_file)
      restore_app_env(:req_llm, :auth_file, original_auth_file)
      restore_app_env(:req_llm, :openai_api_key, original_openai_key)
      restore_app_env(:req_llm, :xai_api_key, original_xai_key)
      restore_system_env("OPENAI_API_KEY", original_openai_env)
      restore_system_env("XAI_API_KEY", original_xai_env)
      Application.ensure_all_started(:req_llm)
      ReqLLM.Providers.initialize()
    end)

    :ok
  end

  test "returns a stable JSON-safe result with runtime versions" do
    result = Doctor.run()

    assert result["schema_version"] == 1
    assert result["status"] in ["ok", "warning"]
    assert Doctor.exit_status(result) == 0

    assert Enum.all?(result["checks"], fn check ->
             Map.keys(check) |> Enum.sort() ==
               ~w(details id layer message remediation status)
           end)

    versions = find_check(result, "runtime.versions")
    assert versions["status"] == "ok"
    assert versions["details"]["req_llm"] == to_string(Application.spec(:req_llm, :vsn))
    assert versions["details"]["elixir"] == System.version()
    assert versions["details"]["otp"] == System.otp_release()
    assert Jason.encode!(result)
  end

  test "does not start ReqLLM or mutate runtime configuration by default" do
    Application.delete_env(:llm_db, :load_dotenv)
    assert :ok = Application.stop(:req_llm)

    result = Doctor.run()

    refute Enum.any?(Application.started_applications(), fn {app, _description, _version} ->
             app == :req_llm
           end)

    assert Application.get_env(:llm_db, :load_dotenv) == nil
    assert find_check(result, "runtime.application")["status"] == "warning"
    assert find_check(result, "providers.registry")["status"] == "warning"
    assert find_check(result, "finch.runtime")["status"] == "warning"
    assert Doctor.exit_status(result) == 0
  end

  test "treats absent optional credentials as a warning with a successful exit" do
    retain_only_provider(:xai)
    delete_xai_credentials()

    result = Doctor.run()
    check = find_check(result, "credentials.configuration")

    assert result["status"] == "warning"
    assert check["status"] == "warning"
    assert check["details"]["configured_providers"] == []
    assert check["details"]["credential_free_providers"] == ["lmstudio", "ollama"]
    assert Doctor.exit_status(result) == 0
  end

  test "treats credential-free local providers as configured without a key" do
    ReqLLM.Test.Env.isolate!(["LMSTUDIO_API_KEY"])
    original_lmstudio_key = Application.get_env(:req_llm, :lmstudio_api_key)
    Application.delete_env(:req_llm, :lmstudio_api_key)
    on_exit(fn -> restore_app_env(:req_llm, :lmstudio_api_key, original_lmstudio_key) end)

    for provider <- [:lmstudio, :ollama] do
      result = Doctor.run(provider: provider)
      check = find_check(result, "credentials.selected_provider")

      assert check["status"] == "ok"
      assert check["details"] == %{"provider" => Atom.to_string(provider), "required" => false}
      assert Doctor.exit_status(result) == 0
    end
  end

  test "reports missing selected-provider credentials as a required error" do
    delete_xai_credentials()

    result = Doctor.run(provider: :xai)
    check = find_check(result, "credentials.selected_provider")

    assert result["status"] == "error"
    assert check["layer"] == "credentials"
    assert check["status"] == "error"
    assert check["remediation"] =~ "XAI_API_KEY"
    assert Doctor.exit_status(result) == 1
  end

  test "does not mistake invalid required credential configuration for presence" do
    System.delete_env("XAI_API_KEY")
    Application.put_env(:req_llm, :xai_api_key, 123)

    result = Doctor.run(provider: :xai)

    assert find_check(result, "credentials.selected_provider")["status"] == "error"
    assert result["status"] == "error"
  end

  test "never includes credential values in human or machine output" do
    secret = "doctor-secret-value-that-must-not-leak"
    Application.put_env(:req_llm, :xai_api_key, secret)
    System.put_env("XAI_API_KEY", secret)

    result = Doctor.run(provider: :xai)
    encoded = Jason.encode!(result)
    human = Doctor.format_human(result)

    assert find_check(result, "credentials.selected_provider")["status"] == "ok"
    refute encoded =~ secret
    refute human =~ secret
  end

  test "inspects OAuth credential presence without refreshes or file changes" do
    path =
      Path.join(
        System.tmp_dir!(),
        "req-llm-doctor-oauth-#{System.unique_integer([:positive])}.json"
      )

    body =
      Jason.encode!(%{
        "openai-codex" => %{
          "access" => "expired-doctor-access-secret",
          "refresh" => "doctor-refresh-secret",
          "expires" => 0
        }
      })

    File.write!(path, body)
    Application.put_env(:req_llm, :oauth_file, path)
    on_exit(fn -> File.rm(path) end)

    result = Doctor.run(provider: :openai_codex)

    Application.delete_env(:req_llm, :openai_api_key)
    System.delete_env("OPENAI_API_KEY")
    default_openai_result = Doctor.run(provider: :openai)

    assert find_check(result, "credentials.selected_provider")["status"] == "ok"
    assert find_check(default_openai_result, "credentials.selected_provider")["status"] == "error"
    assert File.read!(path) == body
    refute Jason.encode!(result) =~ "doctor-refresh-secret"
    refute Jason.encode!(result) =~ path
  end

  test "locates invalid models and missing providers without echoing inputs" do
    invalid_model = "unknown:doctor-sensitive-model-fragment"
    model_result = Doctor.run(model: invalid_model)
    provider_result = Doctor.run(provider: "doctor-provider-that-does-not-exist")

    assert find_check(model_result, "model.resolution")["status"] == "error"
    assert find_check(model_result, "model.resolution")["remediation"]
    refute Jason.encode!(model_result) =~ invalid_model

    assert find_check(provider_result, "providers.registry")["status"] == "error"
    assert find_check(provider_result, "providers.registry")["layer"] == "provider"
    refute Jason.encode!(provider_result) =~ "doctor-provider-that-does-not-exist"
  end

  test "reports the selected request surface without making a request" do
    Application.put_env(:req_llm, :xai_api_key, "doctor-test-key")
    Application.put_env(:req_llm, :openai_api_key, "doctor-test-key")

    result = Doctor.run(model: "openai:gpt-4o-mini", operation: :chat)
    check = find_check(result, "model.surface")

    assert check["status"] == "ok"
    assert check["details"]["surface"] in ["openai_chat_completions", "openai_responses"]
    assert check["details"]["transport"] == "req"
  end

  test "validates Finch pool configuration and only exposes safe fields" do
    Application.put_env(:req_llm, :finch,
      name: ReqLLM.Finch,
      pools: %{
        default: [
          protocols: [:http1],
          size: 2,
          count: 3,
          conn_opts: [proxy_headers: [{"authorization", "doctor-secret"}]]
        ]
      }
    )

    valid = Doctor.run()
    check = find_check(valid, "finch.configuration")

    assert check["status"] == "ok"

    assert check["details"]["pools"] == [
             %{"name" => "default", "protocols" => ["http1"], "size" => 2, "count" => 3}
           ]

    refute Jason.encode!(valid) =~ "doctor-secret"

    Application.put_env(:req_llm, :finch,
      name: ReqLLM.Finch,
      pools: %{default: [protocols: [:http3], size: 0, count: 0]}
    )

    invalid = Doctor.run()
    invalid_check = find_check(invalid, "finch.configuration")

    assert invalid_check["status"] == "error"
    assert invalid_check["layer"] == "finch"
    assert invalid_check["remediation"]
  end

  test "rejects invalid doctor options as configuration errors" do
    result = Doctor.run(operation: :embed)

    assert result["status"] == "error"
    assert find_check(result, "input")["layer"] == "configuration"
    assert Doctor.exit_status(result) == 1
  end

  describe "option validation" do
    test "rejects a non-list argument as a configuration error" do
      result = Doctor.run(%{model: "openai:gpt-4o-mini"})

      assert result["status"] == "error"
      assert [check] = result["checks"]
      assert check["id"] == "input"
      assert check["message"] == "Doctor options must be a keyword list."
      assert check["remediation"] =~ ":start_application?"
    end

    test "rejects unknown option keys without echoing them" do
      result = Doctor.run(model: "openai:gpt-4o-mini", api_key: "doctor-leaked-key")

      assert [check] = result["checks"]
      assert check["message"] == "Unknown doctor options were provided."
      refute Jason.encode!(result) =~ "doctor-leaked-key"
    end
  end

  describe "format_human/1" do
    test "renders each check with its status, remedy and an error and warning summary" do
      result = %{
        "status" => "error",
        "checks" => [
          %{"id" => "a", "status" => "ok", "message" => "fine", "remediation" => nil},
          %{"id" => "b", "status" => "warning", "message" => "hmm", "remediation" => "look"},
          %{"id" => "c", "status" => "error", "message" => "bad", "remediation" => "fix it"}
        ]
      }

      assert Doctor.format_human(result) ==
               Enum.join(
                 [
                   "ReqLLM doctor: ERROR",
                   "OK a: fine",
                   "WARN b: hmm\n  Remedy: look",
                   "ERROR c: bad\n  Remedy: fix it",
                   "1 errors, 1 warnings"
                 ],
                 "\n"
               )
    end
  end

  describe "explicit application startup" do
    @describetag :capture_log

    test "starts a stopped ReqLLM when start_application? is true" do
      assert :ok = Application.stop(:req_llm)

      result = Doctor.run(start_application?: true)

      assert Enum.any?(Application.started_applications(), &match?({:req_llm, _, _}, &1))
      assert find_check(result, "runtime.application")["status"] == "ok"
      assert find_check(result, "finch.runtime")["status"] == "ok"
    end

    test "reports startup failures as errors for every runtime-only check" do
      assert :ok = Application.stop(:req_llm)
      Application.delete_env(:req_llm, :finch)
      ApplicationConfig.put_env(stream_pool_size: 0)

      result = Doctor.run(model: "openai:gpt-4o-mini", start_application?: true)

      assert result["status"] == "error"
      assert Doctor.exit_status(result) == 1
      assert find_check(result, "runtime.application")["message"] == "ReqLLM could not start."
      assert find_check(result, "model.resolution")["status"] == "warning"
      assert find_check(result, "providers.registry")["status"] == "error"
      assert find_check(result, "providers.registry")["message"] =~ "failed to start"
      refute find_check(result, "credentials.configuration")
      refute find_check(result, "model.surface")

      assert find_check(result, "finch.configuration")["message"] ==
               "Finch pool configuration could not be loaded."

      assert find_check(result, "finch.runtime")["message"] =~ "failed to start"
    end
  end

  describe "provider selection" do
    test "accepts a provider that matches the resolved model provider" do
      Application.put_env(:req_llm, :openai_api_key, "doctor-test-key")

      result = Doctor.run(model: "openai:gpt-4o-mini", provider: :openai)
      check = find_check(result, "providers.registry")

      assert check["status"] == "ok"
      assert check["message"] == "Provider openai is registered."
      assert check["details"]["selected"] == "openai"
    end

    test "rejects a provider that differs from the resolved model provider" do
      result = Doctor.run(model: "openai:gpt-4o-mini", provider: :anthropic)
      check = find_check(result, "providers.registry")

      assert check["status"] == "error"
      assert check["message"] =~ "does not match the resolved model provider"
      assert result["status"] == "error"
    end

    test "matches a provider given as a registered provider-name string" do
      Application.put_env(:req_llm, :xai_api_key, "doctor-test-key")

      result = Doctor.run(provider: "xai")

      assert find_check(result, "providers.registry")["details"]["selected"] == "xai"
      assert find_check(result, "credentials.selected_provider")["status"] == "ok"
    end

    test "rejects a provider option that is neither an atom nor a string" do
      result = Doctor.run(provider: 42)

      assert find_check(result, "providers.registry")["message"] ==
               "The requested provider is not registered."
    end
  end

  describe "selected provider credentials" do
    setup do
      ReqLLM.Test.Env.isolate!(
        ~w(AZURE_API_KEY AZURE_OPENAI_API_KEY AZURE_ANTHROPIC_API_KEY AZURE_DEEPSEEK_API_KEY
           AZURE_MAI_API_KEY AZURE_BASE_URL AZURE_OPENAI_BASE_URL AZURE_ANTHROPIC_BASE_URL
           AZURE_DEEPSEEK_BASE_URL AZURE_MAI_BASE_URL GOOGLE_CLOUD_PROJECT REQ_LLM_OAUTH_FILE
           REQ_LLM_AUTH_FILE)
      )

      ApplicationConfig.put_env(azure_api_key: nil, azure: [], google_vertex: [])
      :ok
    end

    test "requires both an Azure key and an Azure base URL" do
      ApplicationConfig.put_env(azure_api_key: "doctor-azure-key")

      missing_url = Doctor.run(provider: :azure)

      ApplicationConfig.put_env(azure: %{"base_url" => "https://doctor.openai.azure.com"})
      configured = Doctor.run(provider: :azure)

      assert find_check(missing_url, "credentials.selected_provider")["status"] == "error"
      assert find_check(configured, "credentials.selected_provider")["status"] == "ok"
    end

    test "falls back to Azure environment variables when the Azure config is not a list or map" do
      ApplicationConfig.put_env(azure: "unused")
      System.put_env("AZURE_OPENAI_API_KEY", "doctor-azure-key")
      System.put_env("AZURE_BASE_URL", "https://doctor.openai.azure.com")

      result = Doctor.run(provider: :azure)

      assert find_check(result, "credentials.selected_provider")["status"] == "ok"
    end

    test "accepts a Vertex project and service account given as maps" do
      System.put_env("GOOGLE_CLOUD_PROJECT", "doctor-project")

      ApplicationConfig.put_env(
        google_vertex: %{service_account_json: %{"type" => "service_account"}}
      )

      result = Doctor.run(provider: :google_vertex)

      assert find_check(result, "credentials.selected_provider")["status"] == "ok"
    end

    test "reads Vertex project and access token from string-keyed config" do
      ApplicationConfig.put_env(
        google_vertex: %{"project_id" => "doctor-project", "access_token" => "doctor-token"}
      )

      result = Doctor.run(provider: :google_vertex)

      assert find_check(result, "credentials.selected_provider")["status"] == "ok"
    end

    test "explains how to configure a missing openai-codex OAuth entry" do
      ApplicationConfig.put_env(
        oauth_file: Path.join(tmp_dir!(), "missing.json"),
        auth_file: nil
      )

      check = find_check(Doctor.run(provider: :openai_codex), "credentials.selected_provider")

      assert check["status"] == "error"

      assert check["remediation"] ==
               "Configure an openai-codex entry in oauth.json, auth.json, or REQ_LLM_OAUTH_FILE."
    end

    test "ignores OAuth entries that are not credential objects" do
      path = Path.join(tmp_dir!(), "oauth.json")
      File.write!(path, Jason.encode!(%{"openai-codex" => "doctor-flat-token"}))
      ApplicationConfig.put_env(oauth_file: path)

      check = find_check(Doctor.run(provider: :openai_codex), "credentials.selected_provider")

      assert check["status"] == "error"
    end

    test "warns when a custom provider declares no inspectable credential source" do
      ProviderRegistration.register_provider(UnknownCredentialProvider)

      check =
        find_check(Doctor.run(provider: :doctor_unknown_probe), "credentials.selected_provider")

      assert check["status"] == "warning"
      assert check["details"] == %{"provider" => "doctor_unknown_probe", "required" => nil}
    end

    test "treats a custom OAuth-default provider as configured from its OAuth file entry" do
      ProviderRegistration.register_provider(OAuthDefaultProvider)
      path = Path.join(tmp_dir!(), "auth.json")
      ApplicationConfig.put_env(oauth_file: nil, auth_file: path)

      File.write!(path, Jason.encode!(%{"doctor_oauth_probe" => %{"refresh_token" => " "}}))
      blank = Doctor.run(provider: :doctor_oauth_probe)

      File.write!(path, Jason.encode!(%{"doctor_oauth_probe" => %{"refresh_token" => "r"}}))
      present = Doctor.run(provider: :doctor_oauth_probe)

      assert find_check(blank, "credentials.selected_provider")["status"] == "error"
      assert find_check(present, "credentials.selected_provider")["status"] == "ok"
    end
  end

  describe "model surface" do
    test "reports the provider-owned surface for providers without a request plan route" do
      Application.put_env(:req_llm, :xai_api_key, "doctor-test-key")

      check = find_check(Doctor.run(model: "xai:grok-3", operation: :object), "model.surface")

      assert check["status"] == "ok"

      assert check["details"] == %{
               "operation" => "object",
               "surface" => "provider_default",
               "provider" => "xai",
               "implementation" => "ReqLLM.Providers.XAI"
             }
    end

    test "reports an unavailable surface when the model wire protocol is unsupported" do
      model = %{
        provider: :anthropic,
        id: "doctor-wire-probe",
        extra: %{wire: %{protocol: "openai_responses"}}
      }

      result = Doctor.run(model: model)
      check = find_check(result, "model.surface")

      assert check["status"] == "error"
      assert check["message"] == "The selected chat surface is unavailable for this model."
      assert check["remediation"] =~ "ReqLLM.plan/3"
    end
  end

  describe "Finch configuration" do
    test "reports origin pools by a generic name and sorts pools by name" do
      Application.put_env(:req_llm, :finch,
        name: ReqLLM.Finch,
        pools: %{
          :default => [size: 1],
          :bulk => [protocols: [:http2], count: 2],
          "https://doctor-secret-host.example" => [size: 4]
        }
      )

      check = find_check(Doctor.run(), "finch.configuration")

      assert check["details"]["pools"] == [
               %{"name" => "bulk", "protocols" => ["http2"], "size" => 50, "count" => 2},
               %{
                 "name" => "configured_origin",
                 "protocols" => ["http1"],
                 "size" => 4,
                 "count" => 1
               },
               %{"name" => "default", "protocols" => ["http1"], "size" => 1, "count" => 1}
             ]

      refute Jason.encode!(check) =~ "doctor-secret-host"
    end

    test "rejects pool settings that are not keyword lists" do
      Application.put_env(:req_llm, :finch, name: ReqLLM.Finch, pools: %{default: %{size: 1}})

      check = find_check(Doctor.run(), "finch.configuration")

      assert check["status"] == "error"
      assert check["message"] == "Finch pool configuration is invalid."
    end

    test "reports a configured Finch name with no running process" do
      Application.put_env(:req_llm, :finch,
        name: ReqLLM.DoctorTest.MissingFinch,
        pools: %{default: [size: 1]}
      )

      result = Doctor.run()

      assert find_check(result, "finch.configuration")["details"]["name"] ==
               "Elixir.ReqLLM.DoctorTest.MissingFinch"

      assert find_check(result, "finch.runtime")["message"] ==
               "The configured Finch process is not running."
    end

    test "reports an invalid Finch process name" do
      Application.put_env(:req_llm, :finch, name: "doctor-finch", pools: %{default: [size: 1]})

      result = Doctor.run()

      assert find_check(result, "finch.configuration")["status"] == "error"

      assert find_check(result, "finch.runtime")["message"] ==
               "The configured Finch process name is invalid."
    end
  end

  defp tmp_dir! do
    dir = Path.join(System.tmp_dir!(), "req-llm-doctor-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp find_check(result, id), do: Enum.find(result["checks"], &(&1["id"] == id))

  defp retain_only_provider(provider) do
    ReqLLM.Providers.list()
    |> Enum.reject(&(&1 == provider))
    |> Enum.each(&ReqLLM.Providers.unregister/1)
  end

  defp delete_xai_credentials do
    Application.delete_env(:req_llm, :xai_api_key)
    System.delete_env("XAI_API_KEY")
  end

  defp restore_app_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_app_env(app, key, value), do: Application.put_env(app, key, value)

  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)
end

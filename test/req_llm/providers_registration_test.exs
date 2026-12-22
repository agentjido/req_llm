defmodule ReqLLM.ProvidersRegistrationTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers
  alias ReqLLM.TestSupport.ApplicationConfig

  defmodule ConfiguredProvider do
    use ReqLLM.Provider,
      id: :providers_configured_probe,
      default_base_url: "https://probe.example",
      default_env_key: "PROVIDERS_PROBE_KEY"
  end

  defmodule KeylessProvider do
    use ReqLLM.Provider, id: :providers_keyless_probe, default_base_url: "https://probe.example"
  end

  defmodule NotAProvider do
    def provider_id, do: :providers_not_a_provider
  end

  setup do
    on_exit(fn ->
      Providers.unregister(:providers_configured_probe)
      Providers.unregister(:providers_keyless_probe)
    end)
  end

  describe "initialize/0" do
    test "registers valid configured custom providers and skips invalid entries" do
      ApplicationConfig.put_env(custom_providers: [ConfiguredProvider, NotAProvider])

      Providers.initialize()

      assert {:ok, ConfiguredProvider} = Providers.get(:providers_configured_probe)
      assert {:error, _} = Providers.get(:providers_not_a_provider)
      assert {:ok, ReqLLM.Providers.OpenAI} = Providers.get(:openai)
    end
  end

  describe "register!/1" do
    test "returns the provider ID for a provider module" do
      assert Providers.register!(KeylessProvider) == :providers_keyless_probe
    end

    test "raises for modules that do not implement the provider behaviour" do
      assert_raise ReqLLM.Error.Invalid.Provider, ~r/does not implement ReqLLM.Provider/, fn ->
        Providers.register!(NotAProvider)
      end
    end

    test "returns a validation error for modules that cannot be loaded" do
      assert {:error, %ReqLLM.Error.Invalid.Provider{} = error} =
               Providers.register(ReqLLM.ProvidersRegistrationTest.Missing)

      assert Exception.message(error) =~
               "Failed to validate provider module ReqLLM.ProvidersRegistrationTest.Missing"
    end
  end

  describe "get_env_key/1" do
    test "returns the declared key, or nil without a declaration or registration" do
      Providers.register!(ConfiguredProvider)
      Providers.register!(KeylessProvider)

      assert Providers.get_env_key(:providers_configured_probe) == "PROVIDERS_PROBE_KEY"
      assert Providers.get_env_key(:openai) == "OPENAI_API_KEY"
      assert Providers.get_env_key(:providers_keyless_probe) == nil
      assert Providers.get_env_key(:providers_unregistered_probe) == nil
    end
  end
end

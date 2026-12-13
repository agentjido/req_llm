defmodule ReqLLM.ProviderExtensionContractTest do
  use ExUnit.Case, async: false

  import ReqLLM.ProviderCase, only: [provider_contract: 1]

  defmodule ExternalProvider do
    use ReqLLM.Provider,
      id: :contract_external,
      default_base_url: "https://contract.example/v1",
      default_env_key: "CONTRACT_EXTERNAL_API_KEY"

    @provider_schema [contract_option: [type: :string]]
  end

  provider_contract(
    provider: ExternalProvider,
    provider_id: :contract_external,
    default_base_url: "https://contract.example/v1",
    provider_options: [:contract_option],
    defaults: true
  )

  defmodule WireProvider do
    use ReqLLM.Provider,
      id: :contract_wire,
      default_base_url: "https://contract.example",
      wire_protocol: :external
  end

  @tag contract: :provider_extension
  test "external providers opt in to a generation wire protocol" do
    refute function_exported?(ExternalProvider, :resolved_wire_protocol, 3)

    for operation <- [:chat, :object] do
      assert WireProvider.resolved_wire_protocol(nil, operation, []) == :external
    end

    assert WireProvider.resolved_wire_protocol(nil, :embedding, []) == :provider
  end

  defmodule OverrideProvider do
    use ReqLLM.Provider,
      id: :contract_override,
      default_base_url: "https://contract.example",
      default_env_key: false,
      auth: false,
      wire_protocol: :openai_chat,
      supported_operations: [:chat]

    def resolved_wire_protocol(_, _, _), do: :local_protocol

    def prepare_request(:chat, _, _, _), do: {:error, :overridden}
    def prepare_request(operation, model, input, opts), do: super(operation, model, input, opts)
  end

  @tag contract: :provider_extension
  test "explicit callbacks override defaults and retain the unsupported operation error" do
    refute function_exported?(OverrideProvider, :default_env_key, 0)
    refute function_exported?(OverrideProvider, :default_auth, 0)
    assert OverrideProvider.resolved_wire_protocol(nil, :chat, []) == :local_protocol
    assert OverrideProvider.prepare_request(:chat, nil, nil, []) == {:error, :overridden}

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             OverrideProvider.prepare_request(:embedding, nil, nil, [])

    assert message ==
             "operation: :embedding not supported by #{inspect(OverrideProvider)}. Supported operations: [:chat]"
  end

  @tag contract: :provider_extension
  test "invalid declarations report the first invalid option" do
    base = [id: :invalid, default_base_url: "local"]

    for {bad, message} <- [
          {[id: "bad", auth: :wrong], ~s(Provider :id must be an atom, got: "bad")},
          {[default_base_url: nil], "Provider :default_base_url must be a string, got: nil"},
          {[default_env_key: true],
           "Provider :default_env_key must be a string or :llmdb, got: true"},
          {[supported_operations: [:chat, 1], wire_protocol: true],
           "Provider :supported_operations must be a list of atoms, got: [:chat, 1]"},
          {[wire_protocol: true, auth: :wrong],
           "Provider :wire_protocol must be an atom or false/nil, got: true"},
          {[auth: :wrong],
           "Provider :auth must be one of :bearer, :optional_bearer, or :none, got: :wrong"}
        ] do
      opts = Keyword.merge(base, bad)

      assert_raise ArgumentError, message, fn ->
        Module.create(
          __MODULE__.InvalidProvider,
          quote(do: use(ReqLLM.Provider, unquote(Macro.escape(opts)))),
          Macro.Env.location(__ENV__)
        )
      end
    end
  end

  defmodule MinimalProvider do
    @behaviour ReqLLM.Provider

    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  @tag contract: :provider_extension
  test "provider contract keeps every optional callback optional" do
    on_exit(fn -> ReqLLM.Providers.unregister(MinimalProvider) end)

    optional_callbacks = ReqLLM.Provider.behaviour_info(:optional_callbacks)

    refute Enum.any?(optional_callbacks, fn {name, arity} ->
             function_exported?(MinimalProvider, name, arity)
           end)

    assert {:ok, MinimalProvider} = ReqLLM.Providers.register(MinimalProvider)
    assert {:ok, MinimalProvider} = ReqLLM.provider(MinimalProvider)
  end
end

defmodule ReqLLM.Provider.AdapterDispatchTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter

  @moduletag contract: :provider_extension

  defmodule DefaultProvider do
    use ReqLLM.Provider,
      id: :adapter_dispatch_default,
      default_base_url: "https://adapter.example/v1"
  end

  defmodule BareProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :adapter_dispatch_bare
    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  defmodule CatalogOverrideProvider do
    use ReqLLM.Provider,
      id: :llmapi,
      default_base_url: "https://adapter.example/v1"
  end

  setup_all do
    ReqLLM.Test.ProviderRegistration.register_provider(DefaultProvider)
    ReqLLM.Test.ProviderRegistration.register_provider(BareProvider)
    ReqLLM.Test.CatalogGatewayCatalog.install!()
  end

  test "registered default and bare providers resolve without catalog execution metadata" do
    for provider <- [DefaultProvider, BareProvider],
        operation <- [:chat, :object, :rerank, :transcription] do
      model = %LLMDB.Model{provider: provider.provider_id(), id: "not-in-the-catalog"}

      assert Adapter.resolve(model, operation, stream: true) == {:ok, provider}
    end
  end

  @tag capture_log: true
  test "the streaming builder returns a preparation error without dispatch" do
    model = %LLMDB.Model{provider: BareProvider.provider_id(), id: "example"}

    assert {:error, :not_implemented} =
             ReqLLM.Provider.Defaults.default_attach_stream(
               BareProvider,
               model,
               ReqLLM.Context.new(),
               [],
               ReqLLM.Finch
             )

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             DefaultProvider.attach_stream(
               model,
               ReqLLM.Context.new(),
               [req_http_options: [plug: :invalid]],
               ReqLLM.Finch
             )
  end

  test "a missing provider fails before capability validation" do
    model = %LLMDB.Model{
      provider: :unknown_dispatch,
      id: "no-embedding",
      capabilities: %{embeddings: false}
    }

    assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :unknown_dispatch}} =
             ReqLLM.Operation.resolve(:embedding, model, "text", [],
               direct_model?: true,
               validate_model: :embedding
             )
  end

  test "catalog model sampling keeps its narrower operation set", %{model: model} do
    assert Adapter.executable?(model)
    assert Adapter.executable?(model, :all)
    refute Adapter.executable?(model, :object)
    refute Adapter.executable?(model, :embedding)
    refute Adapter.executable?(model, :rerank)
    refute Adapter.executable?(%{model | catalog_only: true})
  end

  test "catalog streaming headers and path come from the same execution contract", %{model: model} do
    assert %{path: "/chat/completions", headers: headers} =
             ReqLLM.Providers.CatalogGateway.streaming_http(model, "offline", stream: true)

    assert {"Authorization", "Bearer offline"} in headers
    assert {"Content-Type", "application/json"} in headers
  end

  test "registered provider takes priority over an executable catalog gateway", %{model: model} do
    ReqLLM.Test.ProviderRegistration.register_provider(CatalogOverrideProvider)
    assert {:ok, CatalogOverrideProvider} = ReqLLM.Providers.get(:llmapi)
    object_contract = Map.fetch!(model.execution, :text)
    model = %{model | execution: Map.put(model.execution, :object, object_contract)}

    for operation <- [:chat, :object], dispatch_opts <- [[], [stream: true]] do
      assert {:ok, %{base_url: "https://api.llmapi.ai/v1", path: "/chat/completions"}} =
               ReqLLM.Providers.CatalogGateway.contract(model, operation, dispatch_opts)

      assert Adapter.resolve(model, operation, dispatch_opts) == {:ok, CatalogOverrideProvider}
    end
  end

  test "the gateway distinguishes invalid base URLs from invalid paths", %{model: model} do
    for address <- ["https://host.test?key=x", "file:///tmp", "https://host.test/{model}"] do
      assert {:error, error} =
               ReqLLM.Providers.CatalogGateway.contract(model, :chat, base_url: address)

      assert error.parameter =~ "a full HTTP base URL is required"
    end

    for path <- ["chat", "/", "//host.test/chat", "/chat?v=1"] do
      invalid = put_in(model.execution.text.path, path)
      assert {:error, error} = ReqLLM.Providers.CatalogGateway.contract(invalid, :chat, [])
      assert error.parameter =~ "the execution path must be a plain absolute path"
    end
  end

  test "all other operations use provider lookup without catalog fallback", %{model: model} do
    for operation <- [
          :embedding,
          :image,
          :speech,
          :ocr,
          :video,
          :video_query,
          :video_upload,
          :video_retrieve,
          :compact
        ] do
      for provider <- [DefaultProvider, BareProvider] do
        registered_model = %{model | provider: provider.provider_id()}
        assert Adapter.resolve(registered_model, operation) == {:ok, provider}

        assert Adapter.resolve(registered_model, operation) ==
                 ReqLLM.provider(registered_model.provider)
      end

      assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :llmapi} = error} =
               Adapter.resolve(model, operation, stream: true)

      assert {:error, direct_error} = ReqLLM.provider(model.provider)
      assert %{error | stacktrace: direct_error.stacktrace} === direct_error
    end
  end

  test "evaluation requires an explicit compatible adapter or catalog contract", %{model: model} do
    model = %{
      model
      | capabilities: %{evaluate: true},
        execution: %{
          evaluate: %{
            supported: true,
            family: "openrouter_decisions",
            wire_protocol: "openrouter_decisions",
            path: "/custom/decisions",
            provider_model_id: "wire-evaluator"
          }
        }
    }

    assert Adapter.resolve(model, :evaluate) == {:ok, ReqLLM.Providers.CatalogGateway}

    for provider <- [DefaultProvider, BareProvider] do
      registered_model = %{model | provider: provider.provider_id()}

      assert {:error, error} = Adapter.resolve(registered_model, :evaluate)
      assert Exception.message(error) =~ "registered provider does not implement this protocol"
    end

    assert {:error, error} = Adapter.resolve(%{model | execution: %{}}, :evaluate)
    assert Exception.message(error) =~ "execution.evaluate contract is required"

    assert {:error, invalid} =
             Adapter.resolve(%{model | catalog_only: true, execution: %{}}, :evaluate)

    assert invalid.parameter == error.parameter
  end

  test "chat and object retain the catalog gateway and stream capability checks", %{model: model} do
    object_contract = Map.fetch!(model.execution, :text)
    model = %{model | execution: Map.put(model.execution, :object, object_contract)}

    for operation <- [:chat, :object], opts <- [[], [stream: true]] do
      assert Adapter.resolve(model, operation, opts) == {:ok, ReqLLM.Providers.CatalogGateway}
    end

    non_streaming_model = %{model | capabilities: %{chat: true}}

    assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
             Adapter.resolve(non_streaming_model, :chat, stream: true)

    assert {:error, direct_error} =
             ReqLLM.Providers.CatalogGateway.contract(non_streaming_model, :chat, stream: true)

    assert %{error | stacktrace: direct_error.stacktrace} === direct_error
    assert Exception.message(error) =~ "the model does not declare text streaming support"
  end

  test "catalog gateway rejection retains the operation and important error text", %{model: model} do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
             Adapter.resolve(model, :object)

    assert {:error, direct_error} = ReqLLM.Providers.CatalogGateway.contract(model, :object, [])
    assert %{error | stacktrace: direct_error.stacktrace} === direct_error

    assert error.parameter ==
             "llmapi:vendor/chat-model cannot run object through the catalog gateway: " <>
               "the model needs a supported object execution contract with family " <>
               "openai_chat_compatible and wire protocol openai_chat"
  end
end

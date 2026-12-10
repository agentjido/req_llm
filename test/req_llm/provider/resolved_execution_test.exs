defmodule ReqLLM.Provider.ResolvedExecutionTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Provider.Declarations
  alias ReqLLM.Provider.ResolvedExecution
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input
  alias ReqLLM.Runtime
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse

  defmodule ThirdPartyProvider do
    use ReqLLM.Provider,
      id: :resolved_execution_third_party,
      default_base_url: "https://third-party.resolved-execution.example/v1",
      default_env_key: "RESOLVED_EXECUTION_THIRD_PARTY_API_KEY"
  end

  defmodule CustomSpoofProvider do
    use ReqLLM.Provider,
      id: :google,
      default_base_url: "https://spoof.resolved-execution.example/v1"

    def resolved_wire_protocol(_model, _operation, opts) do
      if pid = Keyword.get(opts, :notify_pid), do: send(pid, :spoof_declaration_called)
      :bedrock_converse
    end
  end

  defmodule CustomThirdPartyWithDeclaration do
    use ReqLLM.Provider,
      id: :resolved_execution_custom_decl,
      default_base_url: "https://custom-decl.resolved-execution.example/v1"

    def resolved_wire_protocol(_model, _operation, opts) do
      if pid = Keyword.get(opts, :notify_pid), do: send(pid, :custom_declaration_called)
      :openai_responses
    end
  end

  defmodule PlanProvider do
    use ReqLLM.Provider,
      id: :resolved_execution_plan,
      default_base_url: "https://plan.resolved-execution.example/v1"

    @impl ReqLLM.Provider
    def prepare_request(operation, _model, input, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:prepared, __MODULE__, operation, input})
      {:ok, Req.new(url: "https://plan.resolved-execution.example/v1")}
    end
  end

  defmodule ExecutionProvider do
    use ReqLLM.Provider,
      id: :resolved_execution_execution,
      default_base_url: "https://execution.resolved-execution.example/v1"

    @impl ReqLLM.Provider
    def prepare_request(operation, _model, input, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:prepared, __MODULE__, operation, input})
      {:ok, Req.new(url: "https://execution.resolved-execution.example/v1")}
    end
  end

  defmodule InProcessProvider do
    use ReqLLM.Provider,
      id: :resolved_execution_in_process,
      default_base_url: "in-process://resolved-execution"

    @impl ReqLLM.Provider
    def stream_transport(_model, _opts), do: :in_process

    @impl ReqLLM.Provider
    def attach_in_process_stream(_model, _context, opts) do
      send(Keyword.fetch!(opts, :test_pid), :in_process_attached)

      {:ok,
       [
         StreamChunk.text("resolved"),
         StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
       ]}
    end
  end

  @azure_openai_opts [
    base_url: "https://contract-resource.openai.azure.com/openai",
    api_key: "fake-azure-key",
    provider_options: [deployment: "contract-deploy"]
  ]
  @azure_foundry_opts [
    base_url: "https://contract-resource.services.ai.azure.com/anthropic",
    api_key: "fake-azure-key",
    provider_options: [deployment: "contract-deploy"]
  ]
  @vertex_opts [
    provider_options: [
      project_id: "contract-project",
      region: "us-east5",
      access_token: "fake-gcp-token"
    ]
  ]
  @bedrock_opts [api_key: "fake-bedrock-key", region: "us-west-2"]
  @mantle_opts [
    api_key: "fake-bedrock-key",
    region: "us-west-2",
    provider_options: [endpoint: :mantle]
  ]
  @bedrock_compatible_opts [
    api_key: "fake-bedrock-key",
    region: "us-west-2",
    provider_options: [runtime_api: :compatible]
  ]

  @weather_tool ReqLLM.Tool.new!(
                  name: "get_weather",
                  description: "Get the weather",
                  parameter_schema: [city: [type: :string, required: true]],
                  callback: &__MODULE__.weather/1
                )

  @rows [
    {"OpenAI Chat", {:openai, "gpt-4o", [extra: %{wire: %{protocol: "openai_chat"}}]}, [],
     :openai_chat},
    {"OpenAI Responses", {:openai, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]},
     [], :openai_responses},
    {"OpenAI inferred Responses", {:openai, "gpt-4o-mini", []}, [], :openai_responses},
    {"Anthropic Messages", {:anthropic, "claude-sonnet-4-5-20250929", []}, [],
     :anthropic_messages},
    {"Google Gemini", {:google, "gemini-2.5-flash", []}, [], :google_gemini},
    {"Google Interactions", {:google, "gemini-2.5-flash", []},
     [provider_options: [google_api: :interactions]], :google_interactions},
    {"Google Interactions from an Interactions-only option", {:google, "gemini-2.5-flash", []},
     [provider_options: [previous_interaction_id: "interaction-1"]], :google_interactions},
    {"Azure OpenAI Chat", {:azure, "gpt-4o", []}, @azure_openai_opts, :openai_chat},
    {"Azure OpenAI Responses",
     {:azure, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]}, @azure_openai_opts,
     :openai_responses},
    {"Azure Codex Responses",
     {:azure, "gpt-5-codex", [extra: %{wire: %{protocol: "openai_codex_responses"}}]},
     @azure_openai_opts, :openai_responses},
    {"Azure Anthropic Messages on Foundry", {:azure, "claude-sonnet-4-5", []},
     @azure_foundry_opts, :anthropic_messages},
    {"Google Vertex Gemini", {:google_vertex, "gemini-2.5-flash", []}, @vertex_opts,
     :google_gemini},
    {"Google Vertex Anthropic", {:google_vertex, "claude-sonnet-4-5@20250929", []}, @vertex_opts,
     :anthropic_messages},
    {"Google Vertex OpenAI-compatible MaaS",
     {:google_vertex, "meta/llama-3.3-70b-instruct-maas", [extra: %{family: "llama-3.3"}]},
     @vertex_opts, :openai_chat},
    {"Google Vertex Mistral", {:google_vertex, "mistral-medium-3", []}, @vertex_opts,
     :openai_chat},
    {"Amazon Bedrock Anthropic on InvokeModel",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @bedrock_opts,
     :anthropic_messages},
    {"Amazon Bedrock Anthropic with forced Converse",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
     @bedrock_opts ++ [provider_options: [use_converse: true]], :bedrock_converse},
    {"Amazon Bedrock Anthropic with tools",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
     @bedrock_opts ++ [tools: [@weather_tool]], :bedrock_converse},
    {"Amazon Bedrock Converse", {:amazon_bedrock, "mistral.mistral-large-2402-v1:0", []},
     @bedrock_opts, :bedrock_converse},
    {"Amazon Bedrock Meta formatter on InvokeModel",
     {:amazon_bedrock, "meta.llama3-1-8b-instruct-v1:0", []}, @bedrock_opts, :bedrock_meta_llama},
    {"Amazon Bedrock OpenAI on InvokeModel", {:amazon_bedrock, "openai.gpt-oss-120b", []},
     @bedrock_opts, :openai_chat},
    {"Amazon Bedrock Converse fallback forced onto InvokeModel",
     {:amazon_bedrock, "mistral.mistral-large-2402-v1:0", []},
     @bedrock_opts ++ [provider_options: [use_converse: false]], :provider},
    {"Amazon Bedrock mantle OpenAI Chat", {:amazon_bedrock, "openai.gpt-oss-120b", []},
     @mantle_opts, :openai_chat},
    {"Amazon Bedrock mantle OpenAI Responses", {:amazon_bedrock, "openai.gpt-5.4", []},
     @mantle_opts, :openai_responses},
    {"Amazon Bedrock mantle Anthropic Messages",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @mantle_opts,
     :anthropic_messages},
    {"Amazon Bedrock runtime compatible OpenAI Chat",
     {:amazon_bedrock, "openai.gpt-oss-120b", []}, @bedrock_compatible_opts, :openai_chat},
    {"Amazon Bedrock runtime compatible OpenAI Responses",
     {:amazon_bedrock, "openai.gpt-5.4", []}, @bedrock_compatible_opts, :openai_responses},
    {"Amazon Bedrock runtime compatible Anthropic Messages",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @bedrock_compatible_opts,
     :anthropic_messages},
    {"OpenRouter", {:openrouter, "anthropic/claude-sonnet-4.5", []}, [], :openai_chat},
    {"Groq", {:groq, "llama-3.3-70b-versatile", []}, [], :openai_chat},
    {"xAI Chat", {:xai, "grok-4", []}, [], :openai_chat},
    {"xAI Responses", {:xai, "grok-4", []}, [provider_options: [xai_api: :responses]],
     :openai_responses},
    {"xAI Responses for built-in tools", {:xai, "grok-4", []},
     [provider_options: [xai_tools: [%{type: "web_search"}]]], :openai_responses},
    {"Meta", {:meta, "muse-spark-1.3", []}, [], :openai_responses},
    {"OpenAI Codex",
     {:openai_codex, "gpt-5-codex", [extra: %{wire: %{protocol: "openai_codex_responses"}}]}, [],
     :openai_responses},
    {"MiniMax", {:minimax, "MiniMax-M2", []}, [], :openai_chat},
    {"Reflection", {:reflection, "resolved-execution-model", []}, [], :openai_chat},
    {"Third-party provider", {:resolved_execution_third_party, "third-party-model", []}, [],
     :provider},
    {"Third-party provider with Responses metadata",
     {:resolved_execution_third_party, "third-party-model",
      [extra: %{wire: %{protocol: "openai_responses"}}]}, [], :provider}
  ]

  @first_party_providers ~w(
    alibaba alibaba_cn amazon_bedrock anthropic atlascloud azure cerebras cheaperinference
    cohere deepseek elevenlabs fireworks_ai github_copilot google google_vertex groq inference
    lmstudio meta minimax mistral moonshotai nearai ollama openai openai_codex openrouter
    reflection stepfun stepfun_ai superlinked typesafe uberllm venice vllm xai zai zai_coder
    zai_coding_plan zenmux
  )a

  def weather(_args), do: {:ok, "sunny"}

  setup do
    ReqLLM.Test.ProviderRegistration.register_provider(ThirdPartyProvider)
    :ok
  end

  describe "resolve_execution/1 selects what the current code selects" do
    for {name, model_spec, opts, wire_protocol} <- @rows do
      @model_spec model_spec
      @opts opts
      @wire_protocol wire_protocol

      test name do
        model = model(@model_spec)

        for operation <- [:chat, :object] do
          assert_equal_selection(model, operation, @opts, @wire_protocol)
        end
      end
    end

    test "every first-party provider family" do
      registered = ReqLLM.Providers.list()

      for provider <- @first_party_providers do
        assert provider in registered
        model = model({provider, generic_model_id(provider), []})
        assert_equal_selection(model, :chat, [], expected_generic_wire(provider))
      end
    end

    test "a catalog gateway model" do
      %{model: model} = ReqLLM.Test.CatalogGatewayCatalog.install!()

      assert {:ok, ReqLLM.Providers.CatalogGateway} = Adapter.resolve(model, :chat)
      assert_equal_selection(model, :chat, [], :openai_chat)
      assert {:error, _reason} = Adapter.resolve(model, :object)
    end

    test "non-generation buffered operations have no response builder" do
      model = model({:openai, "text-embedding-3-small", []})

      for operation <- [:embedding, :speech, :transcription, :image] do
        execution = buffered_execution(model, operation, [])
        assert execution.host == :openai
        assert execution.provider_module == ReqLLM.Providers.OpenAI
        assert execution.api_module == ReqLLM.Providers.OpenAI
        assert execution.wire_protocol == :provider
        assert execution.transport == :req
        assert execution.response_builder == nil
        assert execution.result_policy == ReqLLM.ModelOperation.result_policy(operation)
      end
    end

    test "an Amazon Bedrock model id without a family keeps resolution total" do
      model = model({:amazon_bedrock, "familyless", []})

      assert_raise ArgumentError, fn -> ResponseBuilder.for_model(model) end

      execution = buffered_execution(model, :chat, @mantle_opts)
      assert execution.wire_protocol == :provider
      assert execution.response_builder == nil

      for opts <- [@mantle_opts, @bedrock_opts, @bedrock_compatible_opts] do
        assert ReqLLM.Providers.AmazonBedrock.resolved_wire_protocol(model, :chat, opts) ==
                 :provider
      end
    end

    test "a declaration that raises on unvalidated options resolves to :provider" do
      model = model({:xai, "grok-4", []})
      opts = [provider_options: [xai_tools: ["web_search"]]]

      assert_raise BadMapError, fn ->
        ReqLLM.Providers.XAI.resolved_wire_protocol(model, :chat, opts)
      end

      input = %Input{operation: :chat, model: model, input: "Hello", options: opts}

      assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.XAI, :req)

      assert Adapter.resolve_execution(plan).wire_protocol == :provider
      assert {:error, _reason} = Runtime.prepare(plan, "Hello")
    end

    test "the catalog gateway declares Cohere rerank for rerank" do
      %{model: model} = ReqLLM.Test.CatalogGatewayCatalog.install!()
      gateway = ReqLLM.Providers.CatalogGateway

      assert gateway.resolved_wire_protocol(model, :chat, []) == :openai_chat
      assert gateway.resolved_wire_protocol(model, :object, []) == :openai_chat
      assert gateway.resolved_wire_protocol(model, :rerank, []) == :cohere_rerank
      assert gateway.resolved_wire_protocol(model, :embedding, []) == :provider
    end

    test "a plan without operation policy resolves without a result policy" do
      model = model({:anthropic, "claude-sonnet-4-5-20250929", []})
      input = %Input{operation: :chat, model: model, input: "Hello", options: []}

      assert {:ok, plan} =
               RequestPlan.from_input(input, ReqLLM.Providers.Anthropic, :req,
                 operation_policy: false
               )

      assert %ResolvedExecution{
               host: :anthropic,
               provider_module: ReqLLM.Providers.Anthropic,
               wire_protocol: :anthropic_messages,
               api_module: ReqLLM.Providers.Anthropic,
               transport: :req,
               response_builder: ReqLLM.Providers.Anthropic.ResponseBuilder,
               result_policy: nil
             } == Adapter.resolve_execution(plan)
    end

    test "never trusts custom resolved_wire_protocol/3 declarations under first-party or custom ids" do
      google_model = model({:google, "gemini-2.5-flash", []})

      google_input = %Input{
        operation: :chat,
        model: google_model,
        input: "Hello",
        options: [notify_pid: self()]
      }

      assert {:ok, google_plan} = RequestPlan.from_input(google_input, CustomSpoofProvider, :req)
      assert Adapter.wire_protocol(google_plan) == :provider
      assert Adapter.resolve_execution(google_plan).wire_protocol == :provider
      refute_received :spoof_declaration_called

      custom_model = model({:resolved_execution_custom_decl, "custom-model", []})

      custom_input = %Input{
        operation: :chat,
        model: custom_model,
        input: "Hello",
        options: [notify_pid: self()]
      }

      assert {:ok, custom_plan} =
               RequestPlan.from_input(custom_input, CustomThirdPartyWithDeclaration, :req)

      assert Adapter.wire_protocol(custom_plan) == :provider
      assert Adapter.resolve_execution(custom_plan).wire_protocol == :provider
      refute_received :custom_declaration_called
    end

    test "plan-time execution defers wire_protocol and response_builder until requested" do
      bedrock_model = model({:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []})

      input = %Input{
        operation: :chat,
        model: bedrock_model,
        input: "Hello",
        options: @bedrock_opts
      }

      assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.AmazonBedrock, :req)
      assert %ResolvedExecution{} = plan.execution
      assert plan.execution.host == :amazon_bedrock
      assert plan.execution.provider_module == ReqLLM.Providers.AmazonBedrock
      assert plan.execution.transport == :req
      assert plan.execution.wire_protocol == nil
      assert plan.execution.response_builder == nil

      assert Adapter.wire_protocol(plan) == :anthropic_messages
      assert Adapter.response_builder(plan) == ReqLLM.Provider.Defaults.ResponseBuilder
    end
  end

  describe "resolved_wire_protocol/3 declarations" do
    test "every registered first-party provider declares a protocol for catalog models" do
      protocols = ResolvedExecution.wire_protocols()

      for provider <- ReqLLM.Providers.list() do
        {:ok, provider_module} = ReqLLM.provider(provider)

        if first_party?(provider_module) do
          assert function_exported?(provider_module, :resolved_wire_protocol, 3),
                 "#{inspect(provider_module)} does not declare a wire protocol"

          generic = model({provider, generic_model_id(provider), []})
          assert provider_module.resolved_wire_protocol(generic, :chat, []) in protocols

          for catalog_model <- LLMDB.models(provider),
              {:ok, catalog_model} = ReqLLM.model(catalog_model),
              operation <- [:chat, :object] do
            protocol = provider_module.resolved_wire_protocol(catalog_model, operation, [])

            assert protocol in protocols,
                   "#{inspect(provider_module)} declared #{inspect(protocol)} for #{catalog_model.id}"
          end
        end
      end
    end

    test "operations outside generation resolve to :provider unless the format is named" do
      for provider <- ReqLLM.Providers.list(),
          {:ok, provider_module} = ReqLLM.provider(provider),
          first_party?(provider_module),
          operation <- [:embedding, :image, :speech, :transcription, :evaluate] do
        generic = model({provider, generic_model_id(provider), []})
        assert provider_module.resolved_wire_protocol(generic, operation, []) == :provider
      end

      cohere = model({:cohere, "rerank-v3.5", []})
      assert ReqLLM.Providers.Cohere.resolved_wire_protocol(cohere, :rerank, []) == :cohere_rerank
    end

    test "a third-party provider gets no declaration and resolves to :provider" do
      refute function_exported?(ThirdPartyProvider, :resolved_wire_protocol, 3)
      refute Keyword.has_key?(ThirdPartyProvider.__info__(:functions), :resolved_wire_protocol)

      model = model({:resolved_execution_third_party, "third-party-model", []})

      for operation <- [:chat, :object, :embedding] do
        execution = buffered_execution(model, operation, [])
        assert execution.provider_module == ThirdPartyProvider
        assert execution.wire_protocol == :provider
      end
    end

    @prepared_rows [
      {{:openai, "gpt-4o", [extra: %{wire: %{protocol: "openai_chat"}}]}, [api_key: "k"]},
      {{:openai, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]}, [api_key: "k"]},
      {{:anthropic, "claude-sonnet-4-5-20250929", []}, [api_key: "k"]},
      {{:google, "gemini-2.5-flash", []}, [api_key: "k"]},
      {{:google, "gemini-2.5-flash", []},
       [api_key: "k", provider_options: [google_api: :interactions]]},
      {{:groq, "llama-3.3-70b-versatile", []}, [api_key: "k"]},
      {{:openrouter, "anthropic/claude-sonnet-4.5", []}, [api_key: "k"]},
      {{:xai, "grok-4", []}, [api_key: "k"]},
      {{:xai, "grok-4", []}, [api_key: "k", provider_options: [xai_api: :responses]]},
      {{:xai, "grok-4", []},
       [api_key: "k", provider_options: [xai_tools: [%{type: "web_search"}]]]},
      {{:meta, "muse-spark-1.3", []}, [api_key: "k"]},
      {{:minimax, "MiniMax-M2", []}, [api_key: "k"]},
      {{:azure, "gpt-4o", []}, @azure_openai_opts},
      {{:azure, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]}, @azure_openai_opts},
      {{:azure, "claude-sonnet-4-5", []}, @azure_foundry_opts},
      {{:google_vertex, "gemini-2.5-flash", []}, @vertex_opts},
      {{:google_vertex, "claude-sonnet-4-5@20250929", []}, @vertex_opts},
      {{:google_vertex, "meta/llama-3.3-70b-instruct-maas", [extra: %{family: "llama-3.3"}]},
       @vertex_opts},
      {{:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @bedrock_opts},
      {{:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
       @bedrock_opts ++ [provider_options: [use_converse: true]]},
      {{:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
       @bedrock_opts ++ [tools: [@weather_tool]]},
      {{:amazon_bedrock, "mistral.mistral-large-2402-v1:0", []}, @bedrock_opts},
      {{:amazon_bedrock, "meta.llama3-1-8b-instruct-v1:0", []}, @bedrock_opts},
      {{:amazon_bedrock, "openai.gpt-oss-120b", []}, @bedrock_opts},
      {{:amazon_bedrock, "openai.gpt-oss-120b", []}, @mantle_opts},
      {{:amazon_bedrock, "openai.gpt-5.4", []}, @mantle_opts},
      {{:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @mantle_opts}
    ]

    test "the declared protocol matches the prepared request" do
      for {spec, opts} <- @prepared_rows do
        model = model(spec)
        {:ok, provider_module} = Adapter.resolve(model, :chat)
        protocol = provider_module.resolved_wire_protocol(model, :chat, opts)
        assert {:ok, request} = provider_module.prepare_request(:chat, model, "Hello", opts)

        assert_wire_shape(protocol, request_path(request), prepared_body(request), spec)
      end
    end
  end

  describe "Declarations hardening and O(1) lookup" do
    test "first_party_named/3 serves string lookups from the cached persistent_term index" do
      assert {:ok, ReqLLM.Providers.OpenAI} =
               Declarations.first_party_named("openai", :resolved_wire_protocol, 3)

      assert {:ok, ReqLLM.Providers.Anthropic} =
               Declarations.first_party_named("anthropic", :resolved_wire_protocol, 3)

      assert :error ==
               Declarations.first_party_named("nonexistent_provider", :resolved_wire_protocol, 3)

      assert :error == Declarations.first_party_named(:openai, :resolved_wire_protocol, 3)

      cached = :persistent_term.get({Declarations, :resolved_wire_protocol, 3})
      assert is_map(cached.by_name)
      assert cached.by_name["openai"] == ReqLLM.Providers.OpenAI
      assert MapSet.member?(cached.modules, ReqLLM.Providers.OpenAI)
    end

    test "app_modules/1 loads req_llm modules and raises clearly for a missing application" do
      modules = Declarations.app_modules(:req_llm)
      assert ReqLLM.Providers.OpenAI in modules

      assert_raise RuntimeError, ~r/unable to load :nonexistent_req_llm_app/, fn ->
        Declarations.app_modules(:nonexistent_req_llm_app)
      end
    end

    test "removes dead registered/3 helper" do
      refute function_exported?(Declarations, :registered, 3)
    end
  end

  describe "plans and Runtime" do
    test "every plan constructor populates plan-time execution" do
      model = model({:openai, "gpt-4o", [extra: %{wire: %{protocol: "openai_chat"}}]})
      provider_module = ReqLLM.Providers.OpenAI
      input = %Input{operation: :chat, model: model, input: "Hello", options: []}

      plans = [
        RequestPlan.build(model, :chat, []),
        RequestPlan.from_input(input, provider_module, :req),
        RequestPlan.from_input(input, provider_module, :stream),
        RequestPlan.from_input(input, provider_module, :finch),
        RequestPlan.from_stream_input(input, provider_module, :finch)
      ]

      for result <- plans do
        assert {:ok, %RequestPlan{execution: %ResolvedExecution{} = execution} = plan} = result
        assert execution == Adapter.plan_execution(plan)
        assert execution.wire_protocol == nil
        assert execution.response_builder == nil
        assert Adapter.wire_protocol(plan) == :openai_chat
      end
    end

    test "prepare uses plan-time execution and falls back when execution is nil" do
      model = model({:resolved_execution_plan, "plan-model", []})
      input = %Input{operation: :chat, model: model, input: :input, options: [test_pid: self()]}

      assert {:ok, plan} = RequestPlan.from_input(input, PlanProvider, :req)
      assert plan.execution == Adapter.plan_execution(plan)
      assert {:ok, %Req.Request{}} = Runtime.prepare(plan, :input)
      assert_receive {:prepared, PlanProvider, :chat, :input}

      assert {:ok, %Req.Request{}} = Runtime.prepare(%{plan | execution: nil}, :input)
      assert_receive {:prepared, PlanProvider, :chat, :input}
    end

    test "prepare and prepare_stream call the resolved execution's provider module" do
      model = model({:resolved_execution_plan, "plan-model", []})
      opts = [test_pid: self()]
      input = %Input{operation: :chat, model: model, input: :input, options: opts}

      for transport <- [:req, :finch] do
        assert {:ok, plan} = RequestPlan.from_input(input, PlanProvider, transport)

        execution = %{Adapter.resolve_execution(plan) | provider_module: ExecutionProvider}
        plan = %{plan | execution: execution}

        prepare = if transport == :req, do: &Runtime.prepare/2, else: &Runtime.prepare_stream/2

        assert {:ok, %Req.Request{}} = prepare.(plan, :input)
        assert_receive {:prepared, ExecutionProvider, :chat, :input}
        refute_received {:prepared, PlanProvider, _operation, _input}
      end
    end

    test "execute_stream starts a planned stream and handles nil execution fallback" do
      {:ok, context} = ReqLLM.Context.normalize("Hello")
      model = model({:resolved_execution_in_process, "model", []})
      input = %Input{operation: :chat, model: model, input: context, options: [test_pid: self()]}

      assert {:ok, plan} = RequestPlan.from_input(input, InProcessProvider, :stream)

      assert plan.transport == :in_process
      assert plan.execution == Adapter.plan_execution(plan)
      assert {:ok, %StreamResponse{} = response} = Runtime.execute_stream(plan, context)
      assert_receive :in_process_attached
      assert StreamResponse.text(response) == "resolved"

      assert {:ok, %StreamResponse{} = fallback_response} =
               Runtime.execute_stream(%{plan | execution: nil}, context)

      assert_receive :in_process_attached
      assert StreamResponse.text(fallback_response) == "resolved"
    end

    test "the stream path starts the resolved execution's transport" do
      {:ok, context} = ReqLLM.Context.normalize("Hello")
      model = model({:resolved_execution_in_process, "model", []})
      input = %Input{operation: :chat, model: model, input: context, options: [test_pid: self()]}

      assert {:ok, plan} = RequestPlan.from_input(input, InProcessProvider, :finch)

      execution = %{Adapter.resolve_execution(plan) | transport: :in_process}

      assert {:ok, %StreamResponse{} = response} =
               Runtime.execute_stream(%{plan | execution: execution}, context)

      assert_receive :in_process_attached
      assert StreamResponse.text(response) == "resolved"
    end

    test "plan field fallbacks apply without a resolved execution" do
      model = model({:resolved_execution_plan, "plan-model", []})
      input = %Input{operation: :chat, model: model, input: :input, options: []}
      assert {:ok, plan} = RequestPlan.from_input(input, PlanProvider, :req)
      nil_exec_plan = %{plan | execution: nil}

      assert Adapter.execution_provider_module(nil_exec_plan) == PlanProvider
      assert Adapter.execution_transport(nil_exec_plan) == :req

      execution = %{
        Adapter.resolve_execution(plan)
        | provider_module: ExecutionProvider,
          transport: :finch
      }

      plan = %{plan | execution: execution}
      assert Adapter.execution_provider_module(plan) == ExecutionProvider
      assert Adapter.execution_transport(plan) == :finch
    end
  end

  defp assert_equal_selection(model, operation, opts, wire_protocol) do
    assert {:ok, provider_module} = Adapter.resolve(model, operation)

    input = %Input{operation: operation, model: model, input: "Hello", options: opts}
    assert {:ok, plan} = RequestPlan.from_input(input, provider_module, :req)
    execution = Adapter.resolve_execution(plan)

    assert execution.host == model.provider
    assert execution.provider_module == provider_module
    assert execution.api_module == plan.api_module
    assert execution.transport == :req
    assert execution.response_builder == ResponseBuilder.for_model(model)
    assert execution.result_policy == ReqLLM.ModelOperation.result_policy(operation)
    assert execution.wire_protocol == wire_protocol

    assert {:ok, ^provider_module} = Adapter.resolve(model, operation, stream: true)
    assert {:ok, stream_plan} = RequestPlan.from_input(input, provider_module, :stream)
    stream_execution = Adapter.resolve_execution(stream_plan)

    assert stream_execution.host == model.provider
    assert stream_execution.provider_module == provider_module
    assert stream_execution.api_module == stream_plan.api_module

    assert stream_execution.transport ==
             stream_transport(Adapter.stream_transport(provider_module, model, opts))

    assert stream_execution.response_builder == ResponseBuilder.for_model(model)

    assert stream_execution.result_policy ==
             ReqLLM.ModelOperation.stream_result_policy(operation)

    assert stream_execution.wire_protocol == wire_protocol
  end

  defp buffered_execution(model, operation, opts) do
    {:ok, provider_module} = Adapter.resolve(model, operation)
    input = %Input{operation: operation, model: model, input: "Hello", options: opts}
    {:ok, plan} = RequestPlan.from_input(input, provider_module, :req)
    Adapter.resolve_execution(plan)
  end

  defp first_party?(module), do: String.starts_with?(inspect(module), "ReqLLM.Providers.")

  defp request_path(%Req.Request{url: url}),
    do: url |> URI.to_string() |> URI.parse() |> Map.get(:path)

  defp prepared_body(%Req.Request{} = request) do
    request =
      case Keyword.fetch(request.request_steps, :llm_encode_body) do
        {:ok, step} -> step.(request)
        :error -> request
      end

    if is_binary(request.body) do
      Jason.decode!(request.body)
    else
      request.options |> Map.fetch!(:json) |> Jason.encode!() |> Jason.decode!()
    end
  end

  defp assert_wire_shape(:openai_chat, path, body, spec) do
    assert String.ends_with?(path, "/chat/completions") or String.ends_with?(path, "/invoke"),
           inspect(spec)

    assert Map.has_key?(body, "messages") and not Map.has_key?(body, "input"), inspect(spec)
    refute Map.has_key?(body, "anthropic_version"), inspect(spec)
  end

  defp assert_wire_shape(:openai_responses, path, body, spec) do
    assert String.ends_with?(path, "/responses"), inspect(spec)
    assert Map.has_key?(body, "input") and not Map.has_key?(body, "messages"), inspect(spec)
  end

  defp assert_wire_shape(:anthropic_messages, path, body, spec) do
    assert String.ends_with?(path, "/messages") or String.ends_with?(path, ":rawPredict") or
             String.ends_with?(path, "/invoke"),
           inspect(spec)

    assert Map.has_key?(body, "messages") and Map.has_key?(body, "max_tokens"), inspect(spec)
  end

  defp assert_wire_shape(:google_gemini, path, body, spec) do
    assert String.ends_with?(path, ":generateContent"), inspect(spec)
    assert Map.has_key?(body, "contents"), inspect(spec)
  end

  defp assert_wire_shape(:google_interactions, path, body, spec) do
    assert String.ends_with?(path, "/interactions"), inspect(spec)
    assert Map.has_key?(body, "input"), inspect(spec)
  end

  defp assert_wire_shape(:bedrock_converse, path, body, spec) do
    assert String.ends_with?(path, "/converse"), inspect(spec)
    assert [%{"content" => [%{"text" => _} | _]} | _] = body["messages"]
  end

  defp assert_wire_shape(:bedrock_meta_llama, path, body, spec) do
    assert String.ends_with?(path, "/invoke"), inspect(spec)
    assert is_binary(body["prompt"]) and not Map.has_key?(body, "messages"), inspect(spec)
  end

  defp generic_model_id(:amazon_bedrock), do: "mistral.mistral-large-2402-v1:0"
  defp generic_model_id(_provider), do: "resolved-execution-model"

  defp expected_generic_wire(:anthropic), do: :anthropic_messages
  defp expected_generic_wire(:amazon_bedrock), do: :bedrock_converse
  defp expected_generic_wire(:google), do: :google_gemini

  defp expected_generic_wire(provider) when provider in [:meta, :openai_codex],
    do: :openai_responses

  defp expected_generic_wire(provider)
       when provider in [:azure, :google_vertex, :cohere, :elevenlabs, :typesafe],
       do: :provider

  defp expected_generic_wire(_provider), do: :openai_chat

  defp stream_transport(:http), do: :finch
  defp stream_transport(transport), do: transport

  defp model({provider, id, attrs}) do
    struct!(
      LLMDB.Model,
      Keyword.merge([id: id, provider: provider, capabilities: %{chat: true}], attrs)
    )
  end
end

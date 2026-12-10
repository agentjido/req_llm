defmodule ReqLLM.Provider.ResolvedExecutionTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter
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

  @rows [
    {"OpenAI Chat", {:openai, "gpt-4o", [extra: %{wire: %{protocol: "openai_chat"}}]}, [],
     :openai_chat},
    {"OpenAI Responses", {:openai, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]},
     [], :openai_responses},
    {"OpenAI inferred Responses", {:openai, "gpt-4o-mini", []}, [], :openai_responses},
    {"Anthropic Messages", {:anthropic, "claude-sonnet-4-5-20250929", []}, [],
     :anthropic_messages},
    {"Google Gemini", {:google, "gemini-2.5-flash", []}, [], :provider},
    {"Azure OpenAI Chat", {:azure, "gpt-4o", []}, @azure_openai_opts, :provider},
    {"Azure OpenAI Responses",
     {:azure, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]}, @azure_openai_opts,
     :provider},
    {"Azure Anthropic Messages on Foundry", {:azure, "claude-sonnet-4-5", []},
     @azure_foundry_opts, :provider},
    {"Google Vertex Gemini", {:google_vertex, "gemini-2.5-flash", []}, @vertex_opts, :provider},
    {"Google Vertex Anthropic", {:google_vertex, "claude-sonnet-4-5@20250929", []}, @vertex_opts,
     :provider},
    {"Google Vertex OpenAI-compatible MaaS",
     {:google_vertex, "meta/llama-3.3-70b-instruct-maas", [extra: %{family: "llama-3.3"}]},
     @vertex_opts, :provider},
    {"Amazon Bedrock Anthropic on InvokeModel",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @bedrock_opts, :provider},
    {"Amazon Bedrock Converse", {:amazon_bedrock, "mistral.mistral-large-2402-v1:0", []},
     @bedrock_opts, :provider},
    {"Amazon Bedrock Meta formatter on InvokeModel",
     {:amazon_bedrock, "meta.llama3-1-8b-instruct-v1:0", []}, @bedrock_opts, :provider},
    {"Amazon Bedrock mantle OpenAI Chat", {:amazon_bedrock, "openai.gpt-oss-120b", []},
     @mantle_opts, :openai_chat},
    {"Amazon Bedrock mantle OpenAI Responses", {:amazon_bedrock, "openai.gpt-5.4", []},
     @mantle_opts, :openai_responses},
    {"Amazon Bedrock mantle Anthropic Messages",
     {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []}, @mantle_opts,
     :anthropic_messages},
    {"Amazon Bedrock runtime compatible OpenAI Chat",
     {:amazon_bedrock, "openai.gpt-oss-120b", []}, @bedrock_compatible_opts, :openai_chat},
    {"OpenRouter", {:openrouter, "anthropic/claude-sonnet-4.5", []}, [], :provider},
    {"Groq", {:groq, "llama-3.3-70b-versatile", []}, [], :provider},
    {"xAI", {:xai, "grok-4", []}, [], :provider},
    {"Meta", {:meta, "muse-spark-1.3", []}, [], :provider},
    {"OpenAI Codex",
     {:openai_codex, "gpt-5-codex", [extra: %{wire: %{protocol: "openai_codex_responses"}}]}, [],
     :provider},
    {"MiniMax", {:minimax, "MiniMax-M2", []}, [], :provider},
    {"Reflection", {:reflection, "resolved-execution-model", []}, [], :provider},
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
    end

    test "an old constructor plan resolves without a result policy" do
      model = model({:anthropic, "claude-sonnet-4-5-20250929", []})

      assert {:ok, plan} =
               RequestPlan.from_resolved(model, :chat, ReqLLM.Providers.Anthropic, [], :req)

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
  end

  describe "plans and Runtime" do
    test "every plan constructor leaves execution nil" do
      model = model({:openai, "gpt-4o", [extra: %{wire: %{protocol: "openai_chat"}}]})
      provider_module = ReqLLM.Providers.OpenAI
      input = %Input{operation: :chat, model: model, input: "Hello", options: []}

      plans = [
        RequestPlan.build(model, :chat, []),
        RequestPlan.from_resolved(model, :chat, provider_module, [], :req),
        RequestPlan.from_stream(model, :chat, provider_module, []),
        RequestPlan.from_resolved_stream(model, :chat, provider_module, [], :finch),
        RequestPlan.from_input(input, provider_module, :req),
        RequestPlan.from_input(input, provider_module, :stream),
        RequestPlan.from_stream_input(input, provider_module, :finch)
      ]

      for result <- plans do
        assert {:ok, %RequestPlan{execution: nil}} = result
      end
    end

    test "prepare resolves an old constructor plan and calls its provider module" do
      model = model({:resolved_execution_plan, "plan-model", []})

      assert {:ok, plan} =
               RequestPlan.from_resolved(model, :chat, PlanProvider, [test_pid: self()], :req)

      assert plan.execution == nil
      assert {:ok, %Req.Request{}} = Runtime.prepare(plan, :input)
      assert_receive {:prepared, PlanProvider, :chat, :input}
    end

    test "prepare and prepare_stream call the resolved execution's provider module" do
      model = model({:resolved_execution_plan, "plan-model", []})
      opts = [test_pid: self()]

      for transport <- [:req, :finch] do
        assert {:ok, plan} =
                 RequestPlan.from_resolved_stream(model, :chat, PlanProvider, opts, transport)

        execution = %{Adapter.resolve_execution(plan) | provider_module: ExecutionProvider}
        plan = %{plan | execution: execution}

        prepare = if transport == :req, do: &Runtime.prepare/2, else: &Runtime.prepare_stream/2

        assert {:ok, %Req.Request{}} = prepare.(plan, :input)
        assert_receive {:prepared, ExecutionProvider, :chat, :input}
        refute_received {:prepared, PlanProvider, _operation, _input}
      end
    end

    test "execute_stream starts an old constructor plan" do
      {:ok, context} = ReqLLM.Context.normalize("Hello")
      model = model({:resolved_execution_in_process, "model", []})

      assert {:ok, plan} =
               RequestPlan.from_stream(model, :chat, InProcessProvider, test_pid: self())

      assert plan.transport == :in_process
      assert plan.execution == nil
      assert {:ok, %StreamResponse{} = response} = Runtime.execute_stream(plan, context)
      assert_receive :in_process_attached
      assert StreamResponse.text(response) == "resolved"
    end

    test "the stream path starts the resolved execution's transport" do
      {:ok, context} = ReqLLM.Context.normalize("Hello")
      model = model({:resolved_execution_in_process, "model", []})

      assert {:ok, plan} =
               RequestPlan.from_resolved_stream(
                 model,
                 :chat,
                 InProcessProvider,
                 [test_pid: self()],
                 :finch
               )

      execution = %{Adapter.resolve_execution(plan) | transport: :in_process}

      assert {:ok, %StreamResponse{} = response} =
               Runtime.execute_stream(%{plan | execution: execution}, context)

      assert_receive :in_process_attached
      assert StreamResponse.text(response) == "resolved"
    end

    test "plan field fallbacks apply without a resolved execution" do
      model = model({:resolved_execution_plan, "plan-model", []})
      assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, PlanProvider, [], :req)

      assert Adapter.execution_provider_module(plan) == PlanProvider
      assert Adapter.execution_transport(plan) == :req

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

  defp generic_model_id(:amazon_bedrock), do: "mistral.mistral-large-2402-v1:0"
  defp generic_model_id(_provider), do: "resolved-execution-model"

  defp expected_generic_wire(:openai), do: :openai_chat
  defp expected_generic_wire(:anthropic), do: :anthropic_messages
  defp expected_generic_wire(_provider), do: :provider

  defp stream_transport(:http), do: :finch
  defp stream_transport(transport), do: transport

  defp model({provider, id, attrs}) do
    struct!(
      LLMDB.Model,
      Keyword.merge([id: id, provider: provider, capabilities: %{chat: true}], attrs)
    )
  end
end

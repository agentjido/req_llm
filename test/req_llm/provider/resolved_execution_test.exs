defmodule ReqLLM.Provider.ResolvedExecutionTest do
  use ExUnit.Case, async: false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Provider.Declarations
  alias ReqLLM.Provider.ResolvedExecution
  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input
  alias ReqLLM.Runtime
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse
  alias ReqLLM.Test.Helpers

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
      {:ok, Request.new(url: "https://plan.resolved-execution.example/v1")}
    end
  end

  defmodule ExecutionProvider do
    use ReqLLM.Provider,
      id: :resolved_execution_execution,
      default_base_url: "https://execution.resolved-execution.example/v1"

    @impl ReqLLM.Provider
    def prepare_request(operation, _model, input, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:prepared, __MODULE__, operation, input})
      {:ok, Request.new(url: "https://execution.resolved-execution.example/v1")}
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

  def weather(_args), do: {:ok, "sunny"}

  setup do
    ReqLLM.Test.ProviderRegistration.register_provider(ThirdPartyProvider)
    :ok
  end

  describe "resolved_wire_protocol/3 declarations" do
    test "an Amazon Bedrock model id without a family resolves to :provider" do
      model = model({:amazon_bedrock, "familyless", []})

      for opts <- [@mantle_opts, @bedrock_opts, @bedrock_compatible_opts] do
        assert ReqLLM.Providers.AmazonBedrock.resolved_wire_protocol(model, :chat, opts) ==
                 :provider
      end
    end

    test "the catalog gateway declares Cohere rerank for rerank" do
      %{model: model} = ReqLLM.Test.CatalogGatewayCatalog.install!()
      gateway = ReqLLM.Providers.CatalogGateway

      assert gateway.resolved_wire_protocol(model, :chat, []) == :openai_chat
      assert gateway.resolved_wire_protocol(model, :object, []) == :openai_chat
      assert gateway.resolved_wire_protocol(model, :rerank, []) == :cohere_rerank
      assert gateway.resolved_wire_protocol(model, :embedding, []) == :provider
    end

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

    test "a third-party provider gets no declaration and plans with its provider module" do
      refute function_exported?(ThirdPartyProvider, :resolved_wire_protocol, 3)
      refute Keyword.has_key?(ThirdPartyProvider.__info__(:functions), :resolved_wire_protocol)

      model = model({:resolved_execution_third_party, "third-party-model", []})

      for operation <- [:chat, :object, :embedding] do
        assert {:ok, ThirdPartyProvider} = Adapter.resolve(model, operation)
        input = %Input{operation: operation, model: model, input: "Hello", options: []}
        assert {:ok, plan} = RequestPlan.from_input(input, ThirdPartyProvider, :finch)
        assert plan.execution.provider_module == ThirdPartyProvider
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
        RequestPlan.from_input(input, provider_module, :declared, operation_policy: false),
        RequestPlan.from_input(input, provider_module, :finch),
        RequestPlan.from_input(input, provider_module, :stream),
        RequestPlan.from_input(input, provider_module, :finch, stream?: true),
        RequestPlan.from_stream_input(input, provider_module, :finch)
      ]

      for result <- plans do
        assert {:ok, %RequestPlan{execution: %ResolvedExecution{} = execution} = plan} = result
        assert execution == Adapter.plan_execution(plan)
        assert execution.wire_protocol == nil
        assert execution.response_builder == nil
      end
    end

    test "prepare uses plan-time execution and falls back when execution is nil" do
      model = model({:resolved_execution_plan, "plan-model", []})
      input = %Input{operation: :chat, model: model, input: :input, options: [test_pid: self()]}

      assert {:ok, plan} = RequestPlan.from_input(input, PlanProvider, :finch)
      assert plan.execution == Adapter.plan_execution(plan)
      assert {:ok, %Request{}} = Runtime.prepare(plan, :input)
      assert_receive {:prepared, PlanProvider, :chat, :input}

      assert {:ok, %Request{}} = Runtime.prepare(%{plan | execution: nil}, :input)
      assert_receive {:prepared, PlanProvider, :chat, :input}
    end

    test "prepare calls the resolved execution's provider module" do
      model = model({:resolved_execution_plan, "plan-model", []})
      opts = [test_pid: self()]
      input = %Input{operation: :chat, model: model, input: :input, options: opts}

      assert {:ok, plan} = RequestPlan.from_input(input, PlanProvider, :finch)

      execution = %{Adapter.plan_execution(plan) | provider_module: ExecutionProvider}
      plan = %{plan | execution: execution}

      assert {:ok, %Request{}} = Runtime.prepare(plan, :input)
      assert_receive {:prepared, ExecutionProvider, :chat, :input}
      refute_received {:prepared, PlanProvider, _operation, _input}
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

      execution = %{Adapter.plan_execution(plan) | transport: :in_process}

      assert {:ok, %StreamResponse{} = response} =
               Runtime.execute_stream(%{plan | execution: execution}, context)

      assert_receive :in_process_attached
      assert StreamResponse.text(response) == "resolved"
    end

    test "plan field fallbacks apply without a resolved execution" do
      model = model({:resolved_execution_plan, "plan-model", []})
      input = %Input{operation: :chat, model: model, input: :input, options: []}
      assert {:ok, plan} = RequestPlan.from_input(input, PlanProvider, :finch)
      nil_exec_plan = %{plan | execution: nil}

      assert Adapter.execution_provider_module(nil_exec_plan) == PlanProvider
      assert Adapter.execution_transport(nil_exec_plan) == :finch

      execution = %{
        Adapter.plan_execution(plan)
        | provider_module: ExecutionProvider,
          transport: :in_process
      }

      plan = %{plan | execution: execution}
      assert Adapter.execution_provider_module(plan) == ExecutionProvider
      assert Adapter.execution_transport(plan) == :in_process
    end
  end

  defp first_party?(module), do: String.starts_with?(inspect(module), "ReqLLM.Providers.")

  defp request_path(%Request{} = request),
    do: request |> Request.build_uri() |> Map.get(:path)

  defp prepared_body(%Request{} = request) do
    Helpers.decoded_request_body(request)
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

  defp model({provider, id, attrs}) do
    struct!(
      LLMDB.Model,
      Keyword.merge([id: id, provider: provider, capabilities: %{chat: true}], attrs)
    )
  end
end

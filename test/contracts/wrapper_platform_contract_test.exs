defmodule ReqLLM.WrapperPlatformContractTest do
  @moduledoc """
  Pins what each wrapper platform selects today for a chat request.

  A wrapper platform separates the hosting identity (Azure, Google Vertex,
  Amazon Bedrock, OpenRouter, a custom provider) from the wire identity (OpenAI
  Chat, OpenAI Responses, Anthropic Messages, Gemini, Bedrock Converse). Each
  row records the buffered request, the streaming request, the response
  builder, the request plan, and the option precedence for one representative
  model. The matrix in
  `docs/reference/v2-compatibility-matrix/wrapper-platforms.md` lists the rows.

  The "copy differences" tests pin observable differences between forked
  helper copies, so a later deduplication keeps or deliberately changes them.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.GoogleVertex
  alias ReqLLM.Providers.OpenRouter
  alias ReqLLM.RequestPlan
  alias ReqLLM.Test.Env
  alias ReqLLM.Test.ProviderRegistration

  @moduletag contract: :provider_extension

  defmodule WrapperProvider do
    use ReqLLM.Provider,
      id: :contract_wrapper,
      default_base_url: "https://wrapper.contract.example/v1",
      default_env_key: "CONTRACT_WRAPPER_API_KEY"

    @provider_schema [contract_route: [type: :string]]

    @impl ReqLLM.Provider
    def build_body(operation, model, input, opts) do
      body = ReqLLM.Provider.Defaults.default_build_body(operation, model, input, opts)
      provider_opts = Keyword.get(opts, :provider_options, [])

      case opts[:contract_route] || provider_opts[:contract_route] do
        nil -> body
        route -> Map.put(body, :route, route)
      end
    end
  end

  @azure_openai_base "https://contract-resource.openai.azure.com/openai"
  @azure_foundry_base "https://contract-resource.services.ai.azure.com/anthropic"
  @azure_opts [
    base_url: @azure_openai_base,
    api_key: "fake-azure-key",
    provider_options: [deployment: "contract-deploy"]
  ]
  @azure_foundry_opts [
    base_url: @azure_foundry_base,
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
  @vertex_prefix "/v1/projects/contract-project/locations/us-east5"
  @bedrock_opts [api_key: "fake-bedrock-key", region: "us-west-2"]
  @mantle_opts [
    api_key: "fake-bedrock-key",
    region: "us-west-2",
    provider_options: [endpoint: :mantle]
  ]
  @openrouter_opts [api_key: "fake-openrouter-key"]
  @wrapper_opts [api_key: "fake-wrapper-key"]

  @openai_chat_builder ReqLLM.Provider.Defaults.ResponseBuilder
  @responses_builder ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder
  @anthropic_builder ReqLLM.Providers.Anthropic.ResponseBuilder
  @google_builder ReqLLM.Providers.Google.ResponseBuilder

  @rows [
    %{
      name: "Azure OpenAI Chat",
      module: Azure,
      model: {:azure, "gpt-4o", []},
      opts: @azure_opts,
      url:
        "https://contract-resource.openai.azure.com/openai/deployments/contract-deploy/chat/completions?api-version=2025-04-01-preview",
      auth: {"api-key", "fake-azure-key"},
      extra_headers: [],
      body_keys: ["messages"],
      absent_keys: ["model", "input", "contents"],
      stream_url:
        "https://contract-resource.openai.azure.com/openai/deployments/contract-deploy/chat/completions?api-version=2025-04-01-preview",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true, "stream_options" => %{"include_usage" => true}},
      builder: @openai_chat_builder
    },
    %{
      name: "Azure OpenAI Responses",
      module: Azure,
      model: {:azure, "gpt-5", [extra: %{wire: %{protocol: "openai_responses"}}]},
      opts: @azure_opts,
      url:
        "https://contract-resource.openai.azure.com/openai/responses?api-version=2025-04-01-preview",
      auth: {"api-key", "fake-azure-key"},
      extra_headers: [],
      body_keys: ["input", "model"],
      absent_keys: ["messages", "contents"],
      stream_url:
        "https://contract-resource.openai.azure.com/openai/responses?api-version=2025-04-01-preview",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true},
      builder: @responses_builder
    },
    %{
      name: "Azure Anthropic Messages on Foundry",
      module: Azure,
      model: {:azure, "claude-sonnet-4-5", []},
      opts: @azure_foundry_opts,
      url: "https://contract-resource.services.ai.azure.com/anthropic/v1/messages",
      auth: {"x-api-key", "fake-azure-key"},
      extra_headers: [{"anthropic-version", "2023-06-01"}],
      body_keys: ["messages", "max_tokens", "model"],
      absent_keys: ["anthropic_version", "input", "contents"],
      stream_url: "https://contract-resource.services.ai.azure.com/anthropic/v1/messages",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true},
      builder: @openai_chat_builder
    },
    %{
      name: "Google Vertex Gemini",
      module: GoogleVertex,
      model: {:google_vertex, "gemini-2.5-flash", []},
      opts: @vertex_opts,
      url:
        "https://us-east5-aiplatform.googleapis.com#{@vertex_prefix}/publishers/google/models/gemini-2.5-flash:generateContent",
      auth: {"authorization", "Bearer fake-gcp-token"},
      extra_headers: [],
      body_keys: ["contents"],
      absent_keys: ["messages", "model", "stream"],
      stream_url:
        "https://us-east5-aiplatform.googleapis.com#{@vertex_prefix}/publishers/google/models/gemini-2.5-flash:streamGenerateContent",
      stream_accept: "text/event-stream",
      stream_marker: %{},
      stream_absent_keys: ["stream"],
      builder: @google_builder
    },
    %{
      name: "Google Vertex Anthropic",
      module: GoogleVertex,
      model: {:google_vertex, "claude-sonnet-4-5@20250929", []},
      opts: @vertex_opts,
      url:
        "https://us-east5-aiplatform.googleapis.com#{@vertex_prefix}/publishers/anthropic/models/claude-sonnet-4-5@20250929:rawPredict",
      auth: {"authorization", "Bearer fake-gcp-token"},
      extra_headers: [],
      body_keys: ["anthropic_version", "messages", "max_tokens"],
      absent_keys: ["model", "contents"],
      stream_url:
        "https://us-east5-aiplatform.googleapis.com#{@vertex_prefix}/publishers/anthropic/models/claude-sonnet-4-5@20250929:streamRawPredict",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true},
      builder: @anthropic_builder
    },
    %{
      name: "Google Vertex OpenAI-compatible MaaS",
      module: GoogleVertex,
      model:
        {:google_vertex, "meta/llama-3.3-70b-instruct-maas", [extra: %{family: "llama-3.3"}]},
      opts: @vertex_opts,
      url:
        "https://us-east5-aiplatform.googleapis.com#{@vertex_prefix}/endpoints/openapi/chat/completions",
      auth: {"authorization", "Bearer fake-gcp-token"},
      extra_headers: [],
      body_keys: ["messages", "model"],
      absent_keys: ["contents", "anthropic_version"],
      stream_url:
        "https://us-east5-aiplatform.googleapis.com#{@vertex_prefix}/endpoints/openapi/chat/completions",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true, "stream_options" => %{"include_usage" => true}},
      builder: @google_builder
    },
    %{
      name: "Amazon Bedrock Anthropic on InvokeModel",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
      opts: @bedrock_opts,
      url:
        "https://bedrock-runtime.us-west-2.amazonaws.com/model/anthropic.claude-haiku-4-5-20251001-v1:0/invoke",
      auth: {"authorization", "Bearer fake-bedrock-key"},
      extra_headers: [],
      body_keys: ["anthropic_version", "messages", "max_tokens"],
      absent_keys: ["model", "stream"],
      stream_url:
        "https://bedrock-runtime.us-west-2.amazonaws.com/model/anthropic.claude-haiku-4-5-20251001-v1:0/invoke-with-response-stream",
      stream_accept: "application/vnd.amazon.eventstream",
      stream_marker: %{},
      stream_absent_keys: ["stream"],
      builder: @openai_chat_builder
    },
    %{
      name: "Amazon Bedrock Converse",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "mistral.mistral-large-2402-v1:0", []},
      opts: @bedrock_opts,
      url:
        "https://bedrock-runtime.us-west-2.amazonaws.com/model/mistral.mistral-large-2402-v1:0/converse",
      auth: {"authorization", "Bearer fake-bedrock-key"},
      extra_headers: [],
      body_keys: ["messages"],
      absent_keys: ["model", "stream", "anthropic_version", "prompt"],
      first_message_content: [%{"text" => "Hello"}],
      stream_url:
        "https://bedrock-runtime.us-west-2.amazonaws.com/model/mistral.mistral-large-2402-v1:0/converse-stream",
      stream_accept: "application/vnd.amazon.eventstream",
      stream_marker: %{},
      stream_absent_keys: ["stream"],
      builder: @openai_chat_builder
    },
    %{
      name: "Amazon Bedrock Meta formatter on InvokeModel",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "meta.llama3-1-8b-instruct-v1:0", []},
      opts: @bedrock_opts,
      url:
        "https://bedrock-runtime.us-west-2.amazonaws.com/model/meta.llama3-1-8b-instruct-v1:0/invoke",
      auth: {"authorization", "Bearer fake-bedrock-key"},
      extra_headers: [],
      body_keys: ["prompt"],
      absent_keys: ["messages", "model", "stream"],
      stream_url:
        "https://bedrock-runtime.us-west-2.amazonaws.com/model/meta.llama3-1-8b-instruct-v1:0/invoke-with-response-stream",
      stream_accept: "application/vnd.amazon.eventstream",
      stream_marker: %{},
      stream_absent_keys: ["stream"],
      builder: @openai_chat_builder
    },
    %{
      name: "Amazon Bedrock mantle OpenAI Chat",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "openai.gpt-oss-120b", []},
      opts: @mantle_opts,
      url: "https://bedrock-mantle.us-west-2.api.aws/v1/chat/completions",
      auth: {"authorization", "Bearer fake-bedrock-key"},
      extra_headers: [],
      body_keys: ["messages", "model"],
      absent_keys: ["input", "prompt"],
      stream_url: "https://bedrock-mantle.us-west-2.api.aws/v1/chat/completions",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true, "stream_options" => %{"include_usage" => true}},
      builder: @openai_chat_builder
    },
    %{
      name: "Amazon Bedrock mantle OpenAI Responses",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "openai.gpt-5.4", []},
      opts: @mantle_opts,
      url: "https://bedrock-mantle.us-west-2.api.aws/openai/v1/responses",
      auth: {"authorization", "Bearer fake-bedrock-key"},
      extra_headers: [],
      body_keys: ["input", "model", "store"],
      absent_keys: ["messages"],
      stream_url: "https://bedrock-mantle.us-west-2.api.aws/openai/v1/responses",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true},
      builder: @responses_builder
    },
    %{
      name: "Amazon Bedrock mantle Anthropic Messages",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
      opts: @mantle_opts,
      url: "https://bedrock-mantle.us-west-2.api.aws/anthropic/v1/messages",
      auth: {"x-api-key", "fake-bedrock-key"},
      extra_headers: [{"anthropic-version", "2023-06-01"}],
      body_keys: ["messages", "model", "max_tokens"],
      absent_keys: ["anthropic_version", "input"],
      stream_url: "https://bedrock-mantle.us-west-2.api.aws/anthropic/v1/messages",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true},
      builder: @openai_chat_builder
    },
    %{
      name: "OpenRouter OpenAI Chat",
      module: OpenRouter,
      model: {:openrouter, "anthropic/claude-sonnet-4.5", []},
      opts: @openrouter_opts,
      url: "https://openrouter.ai/api/v1/chat/completions",
      auth: {"authorization", "Bearer fake-openrouter-key"},
      extra_headers: [],
      body_keys: ["messages", "model"],
      absent_keys: ["input", "anthropic_version"],
      stream_url: "https://openrouter.ai/api/v1/chat/completions",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true, "stream_options" => %{"include_usage" => true}},
      builder: @openai_chat_builder
    },
    %{
      name: "Custom provider wrapping OpenAI Chat",
      module: WrapperProvider,
      model: {:contract_wrapper, "wrapped-model", []},
      opts: @wrapper_opts,
      url: "https://wrapper.contract.example/v1/chat/completions",
      auth: {"authorization", "Bearer fake-wrapper-key"},
      extra_headers: [],
      body_keys: ["messages", "model"],
      absent_keys: ["input"],
      stream_url: "https://wrapper.contract.example/v1/chat/completions",
      stream_accept: "text/event-stream",
      stream_marker: %{"stream" => true},
      builder: @openai_chat_builder
    }
  ]

  @precedence [
    %{
      name: "Azure api_version",
      module: Azure,
      model: {:azure, "gpt-4o", []},
      opts: [base_url: @azure_openai_base, api_key: "fake-azure-key"],
      fixed: [deployment: "contract-deploy"],
      namespace: :azure,
      key: :api_version,
      flat: "2024-10-21",
      namespaced: "2025-01-01-preview",
      observe: :api_version_query
    },
    %{
      name: "Google Vertex labels",
      module: GoogleVertex,
      model: {:google_vertex, "gemini-2.5-flash", []},
      opts: [],
      fixed: [project_id: "contract-project", access_token: "fake-gcp-token"],
      namespace: :google_vertex,
      key: :labels,
      flat: %{"team" => "flat"},
      namespaced: %{"team" => "namespaced"},
      observe: {:body, "labels"}
    },
    %{
      name: "Amazon Bedrock region",
      module: AmazonBedrock,
      model: {:amazon_bedrock, "anthropic.claude-haiku-4-5-20251001-v1:0", []},
      opts: [api_key: "fake-bedrock-key"],
      fixed: [],
      namespace: :amazon_bedrock,
      key: :region,
      flat: "eu-west-1",
      namespaced: "ap-south-1",
      observe: :region_host
    },
    %{
      name: "OpenRouter openrouter_route",
      module: OpenRouter,
      model: {:openrouter, "anthropic/claude-sonnet-4.5", []},
      opts: [api_key: "fake-openrouter-key"],
      fixed: [],
      namespace: :openrouter,
      key: :openrouter_route,
      flat: "fallback",
      namespaced: "namespaced-route",
      observe: {:body, "route"}
    },
    %{
      name: "Custom provider contract_route",
      module: WrapperProvider,
      model: {:contract_wrapper, "wrapped-model", []},
      opts: [api_key: "fake-wrapper-key"],
      fixed: [],
      namespace: :contract_wrapper,
      key: :contract_route,
      flat: "flat-route",
      namespaced: "namespaced-route",
      observe: {:body, "route"}
    }
  ]

  setup do
    Env.isolate!(["GOOGLE_CLOUD_REGION", "GOOGLE_CLOUD_PROJECT"])
    ProviderRegistration.register_provider(WrapperProvider)
    :ok
  end

  test "the hosted OpenAI object adapters preserve caller tools after the schema tool" do
    caller =
      ReqLLM.Tool.new!(
        name: "count",
        description: "Count",
        parameter_schema: [],
        callback: fn _ -> {:ok, 3} end
      )

    {:ok, schema} = ReqLLM.Schema.compile(city: [type: :string, required: true])
    opts = [operation: :object, compiled_schema: schema, tools: [caller]]

    for adapter <- [AmazonBedrock.OpenAI, GoogleVertex.OpenAICompat] do
      body = adapter.format_request("gpt-oss-120b", context(), opts)
      assert Enum.map(body.tools, & &1["function"]["name"]) == ["structured_output", "count"]
      assert body.tool_choice == %{type: "function", function: %{name: "structured_output"}}
      assert get_in(hd(body.tools), ["function", "parameters", "required"]) == ["city"]
    end
  end

  describe "wrapper platform selection" do
    for row <- @rows do
      @row Map.merge(%{stream_absent_keys: [], first_message_content: nil}, row)

      test "#{@row.name} pins the buffered request" do
        row = @row
        request = buffered_request(row, row.opts)
        body = buffered_body(request)

        assert request.method == :post
        assert buffered_url(request) == row.url
        assert_auth_header(buffered_headers(request), row.auth)

        for {name, value} <- row.extra_headers do
          assert ReqLLM.HTTP.Request.get_header(request, name) == value
        end

        assert_body_keys(body, row.body_keys, row.absent_keys)

        assert_first_message_content(body, row.first_message_content)
      end

      test "#{@row.name} pins the streaming request" do
        row = @row
        model = model(row.model)

        stream_opts = Keyword.put(row.opts, :stream, true)

        assert {:ok, %ReqLLM.HTTP.Request{} = raw_request} =
                 row.module.prepare_request(:chat, model, context(), stream_opts)

        {:ok, stream_request} = ReqLLM.HTTP.Request.run_before_attempt(raw_request)
        headers = buffered_headers(stream_request)
        body = buffered_body(stream_request)

        assert stream_request.method == :post
        assert buffered_url(stream_request) == row.stream_url
        assert headers["accept"] == row.stream_accept
        assert_stream_auth_header(headers, row.auth)

        for {name, value} <- row.extra_headers do
          assert headers[String.downcase(name)] == value
        end

        assert Map.take(body, Map.keys(row.stream_marker)) == row.stream_marker

        for key <- row.stream_absent_keys do
          refute Map.has_key?(body, key)
        end

        assert_body_keys(body, row.body_keys, row.absent_keys -- ["stream"])
      end

      test "#{@row.name} pins the response builder and request plan" do
        row = @row
        model = model(row.model)
        provider = model.provider

        assert ResponseBuilder.for_model(model) == row.builder

        declared_input = %RequestPlan.Input{
          operation: :chat,
          model: model,
          input: nil,
          options: []
        }

        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
                 RequestPlan.from_input(declared_input, row.module, :declared)

        assert Exception.message(error) =~
                 "request planning does not define an execution surface for provider #{inspect(provider)}"

        input = %RequestPlan.Input{
          operation: :chat,
          model: model,
          input: "Hello",
          options: row.opts
        }

        assert {:ok, %RequestPlan{} = buffered_plan} =
                 RequestPlan.from_input(input, row.module, :finch)

        assert {:ok, %RequestPlan{} = stream_plan} =
                 RequestPlan.from_input(input, row.module, :stream)

        for {plan, transport} <- [{buffered_plan, :finch}, {stream_plan, :finch}] do
          assert %RequestPlan{
                   provider: ^provider,
                   surface: :provider,
                   provider_module: provider_module,
                   api_module: api_module,
                   transport: ^transport,
                   warnings: []
                 } = plan

          assert provider_module == row.module
          assert api_module == row.module
        end
      end
    end
  end

  describe "provider option precedence" do
    for row <- @precedence do
      @row row

      test "#{@row.name} applies the flat value, the namespaced value, and lets the namespace win" do
        row = @row

        cases = [
          {[{row.key, row.flat}], row.flat},
          {[{row.namespace, [{row.key, row.namespaced}]}], row.namespaced},
          {[{row.key, row.flat}, {row.namespace, [{row.key, row.namespaced}]}], row.namespaced}
        ]

        for {provider_options, expected} <- cases do
          opts = Keyword.put(row.opts, :provider_options, row.fixed ++ provider_options)

          assert observe_buffered(row, opts) == expected
          assert observe_stream(row, opts) == expected
        end
      end
    end

    @tag suspected_defect: true
    test "Google Vertex ignores a namespaced region and keeps the flat region" do
      model = model({:google_vertex, "gemini-2.5-flash", []})
      credentials = [project_id: "contract-project", access_token: "fake-gcp-token"]

      cases = [
        {credentials ++ [google_vertex: [region: "europe-west4"]], "aiplatform.googleapis.com"},
        {credentials ++ [region: "us-east5", google_vertex: [region: "europe-west4"]],
         "us-east5-aiplatform.googleapis.com"}
      ]

      for {provider_options, host} <- cases do
        opts = [provider_options: provider_options]

        assert {:ok, request} = GoogleVertex.prepare_request(:chat, model, context(), opts)
        assert ReqLLM.HTTP.Request.build_uri(request).host == host

        assert {:ok, stream_request} =
                 GoogleVertex.prepare_request(
                   :chat,
                   model,
                   context(),
                   Keyword.put(opts, :stream, true)
                 )

        assert ReqLLM.HTTP.Request.build_uri(stream_request).host == host
      end
    end

    @tag suspected_defect: true
    test "Google Vertex ignores namespaced credentials" do
      model = model({:google_vertex, "gemini-2.5-flash", []})

      opts = [
        provider_options: [
          google_vertex: [project_id: "contract-project", access_token: "fake-gcp-token"]
        ]
      ]

      assert_raise ArgumentError, ~r/Google Cloud project ID required/, fn ->
        GoogleVertex.prepare_request(:chat, model, context(), opts)
      end
    end
  end

  describe "copy differences" do
    @claude_targets [
      {:anthropic, Anthropic, {:anthropic, "claude-sonnet-4-5-20250929", []},
       [api_key: "fake-anthropic-key"]},
      {:azure, Azure, {:azure, "claude-sonnet-4-5", []}, @azure_foundry_opts},
      {:google_vertex, GoogleVertex, {:google_vertex, "claude-sonnet-4-5@20250929", []},
       @vertex_opts},
      {:amazon_bedrock, AmazonBedrock,
       {:amazon_bedrock, "anthropic.claude-sonnet-4-5-20250929-v1:0", []},
       [
         api_key: "fake-bedrock-key",
         region: "us-west-2",
         provider_options: [use_converse: false]
       ]}
    ]

    @tag suspected_defect: true
    test "maybe_add_tools encodes an atom tool_choice differently per Claude copy" do
      expected = %{
        anthropic: %{"type" => "auto"},
        azure: "auto",
        google_vertex: "auto",
        amazon_bedrock: %{"type" => "auto"}
      }

      for {name, module, model_spec, opts} <- @claude_targets do
        body =
          module
          |> claude_request(
            model_spec,
            context(),
            opts ++ [tools: [lookup_tool()], tool_choice: :auto]
          )
          |> buffered_body()

        assert body["tool_choice"] == expected[name]
        assert [%{"name" => "lookup"}] = body["tools"]
      end
    end

    test "maybe_add_tools adds stub tools for tool history only in the Azure and Bedrock copies" do
      expected = %{
        anthropic: [],
        azure: ["lookup", "__tool_result_placeholder__"],
        google_vertex: [],
        amazon_bedrock: ["lookup", "__tool_result_placeholder__"]
      }

      for {name, module, model_spec, opts} <- @claude_targets do
        body =
          module
          |> claude_request(model_spec, tool_history(), opts)
          |> buffered_body()

        assert Enum.map(body["tools"] || [], & &1["name"]) == expected[name]
      end
    end

    test "reasoning_token_budget translation and ensure_min_max_tokens differ per Claude copy" do
      expected = %{
        azure: %{
          "max_tokens" => 4201,
          "temperature" => 1.0,
          "thinking" => %{"budget_tokens" => 4000, "type" => "enabled"}
        },
        google_vertex: %{
          "max_tokens" => 4201,
          "temperature" => 1.0,
          "thinking" => %{"budget_tokens" => 4000, "type" => "enabled"}
        },
        amazon_bedrock: %{"max_tokens" => 1000, "temperature" => 0.5}
      }

      for {name, module, model_spec, opts} <- @claude_targets, name != :anthropic do
        body =
          module
          |> claude_request(
            reasoning_model(model_spec),
            context(),
            opts ++ [reasoning_token_budget: 4000, max_tokens: 1000, temperature: 0.5]
          )
          |> buffered_body()

        assert Map.take(body, ["max_tokens", "temperature", "thinking"]) == expected[name]
      end
    end

    @tag suspected_defect: true
    test "reasoning_effort translation differs per Claude copy" do
      expected = %{
        anthropic: %{
          "max_tokens" => 1225,
          "thinking" => %{"budget_tokens" => 1024, "type" => "enabled"}
        },
        azure: %{
          "max_tokens" => 1225,
          "temperature" => 1.0,
          "thinking" => %{"budget_tokens" => 1024, "type" => "enabled"}
        },
        google_vertex: %{
          "max_tokens" => 1225,
          "temperature" => 1.0,
          "thinking" => %{"budget_tokens" => 1024, "type" => "enabled"}
        },
        amazon_bedrock: %{
          "max_tokens" => 1000,
          "thinking" => %{"budget_tokens" => 1024, "type" => "enabled"}
        }
      }

      for {name, module, model_spec, opts} <- @claude_targets do
        body =
          module
          |> claude_request(
            reasoning_model(model_spec),
            context(),
            opts ++ [reasoning_effort: :low, max_tokens: 1000]
          )
          |> buffered_body()

        assert Map.take(body, ["max_tokens", "temperature", "thinking"]) == expected[name]
      end
    end

    @tag suspected_defect: true
    test "the hand-written Bedrock OpenAI decode differs from the shared OpenAI decode" do
      bedrock = decode_openai_chat(:bedrock)
      vertex = decode_openai_chat(:google_vertex)
      azure = decode_openai_chat(:azure)

      assert ReqLLM.Response.text(bedrock) == "Hi there"
      assert bedrock.finish_reason == :stop
      assert bedrock.usage.reasoning_tokens == 0
      assert ReqLLM.Response.thinking(bedrock) == ""
      assert length(bedrock.context.messages) == 1

      for response <- [vertex, azure] do
        assert ReqLLM.Response.text(response) == "Hi there"
        assert response.finish_reason == :content_filter
        assert response.usage.reasoning_tokens == 2
        assert ReqLLM.Response.thinking(response) == "Thinking"
        assert length(response.context.messages) == 2
      end

      for response <- [bedrock, vertex, azure] do
        assert response.id == "chatcmpl-contract"
        assert response.provider_meta == %{"system_fingerprint" => "fp-contract"}
      end
    end

    test "extract_and_set_object copies read only the structured_output tool call" do
      tool_body =
        openai_chat_body(%{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{
              "id" => "call_contract",
              "type" => "function",
              "function" => %{"name" => "structured_output", "arguments" => ~s({"name":"Ada"})}
            }
          ]
        })

      text_body = openai_chat_body(%{"role" => "assistant", "content" => ~s({"name":"Ada"})})

      for target <- [:bedrock, :google_vertex, :azure] do
        assert decode_openai_chat(target, tool_body, :object).object == %{"name" => "Ada"}
        assert decode_openai_chat(target, text_body, :object).object == nil
      end
    end

    @tag suspected_defect: true
    test "Azure Foundry Claude encodes the model key twice" do
      request =
        buffered_request(
          %{module: Azure, model: {:azure, "claude-sonnet-4-5", []}},
          @azure_foundry_opts
        )

      json = Jason.encode!(request.options[:json])

      assert request.options[:json][:model] == "claude-sonnet-4-5"
      assert request.options[:json]["model"] == "contract-deploy"
      assert length(Regex.scan(~r/"model":/, json)) == 2

      model = model({:azure, "claude-sonnet-4-5", []})

      assert {:ok, stream_request} =
               Azure.prepare_request(
                 :chat,
                 model,
                 context(),
                 Keyword.put(@azure_foundry_opts, :stream, true)
               )

      stream_json = Jason.encode!(stream_request.options[:json])
      assert length(Regex.scan(~r/"model":/, stream_json)) == 2
    end
  end

  defp model({provider, id, attrs}) do
    struct!(
      LLMDB.Model,
      Keyword.merge([id: id, provider: provider, capabilities: %{chat: true}], attrs)
    )
  end

  defp reasoning_model({provider, id, attrs}) do
    {provider, id, Keyword.put(attrs, :capabilities, %{chat: true, reasoning: %{enabled: true}})}
  end

  defp context, do: ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

  defp tool_history do
    call = ReqLLM.ToolCall.new("toolu_contract", "lookup", ~s({"q":"a"}))

    ReqLLM.Context.new([
      ReqLLM.Context.user("Hello"),
      ReqLLM.Context.assistant("", tool_calls: [call]),
      ReqLLM.Context.tool_result("toolu_contract", "result")
    ])
  end

  defp lookup_tool do
    ReqLLM.Tool.new!(
      name: "lookup",
      description: "Look up a value",
      parameter_schema: [q: [type: :string]],
      callback: fn _args -> {:ok, "value"} end
    )
  end

  defp buffered_request(row, opts) do
    assert {:ok, %ReqLLM.HTTP.Request{} = request} =
             row.module.prepare_request(:chat, model(row.model), context(), opts)

    request
  end

  defp claude_request(module, model_spec, context, opts) do
    assert {:ok, %ReqLLM.HTTP.Request{} = request} =
             module.prepare_request(:chat, model(model_spec), context, opts)

    request
  end

  defp run_before_attempt!(request) do
    {:ok, updated} = ReqLLM.HTTP.Request.run_before_attempt(request)
    updated
  end

  defp buffered_body(request) do
    if is_binary(request.body) do
      Jason.decode!(request.body)
    else
      request.options |> Map.fetch!(:json) |> Jason.encode!() |> Jason.decode!()
    end
  end

  defp buffered_headers(request) do
    request
    |> run_before_attempt!()
    |> Map.fetch!(:headers)
    |> Map.new(fn {name, value} -> {String.downcase(name), value} end)
  end

  defp buffered_url(%ReqLLM.HTTP.Request{} = request) do
    ReqLLM.HTTP.Request.build_url(request)
  end

  defp assert_auth_header(headers, {name, value}) do
    assert Map.get(headers, String.downcase(name)) == value
  end

  defp assert_stream_auth_header(headers, {name, value}) do
    assert headers[String.downcase(name)] == value
  end

  defp assert_first_message_content(_body, nil), do: :ok

  defp assert_first_message_content(body, expected) do
    assert [%{"content" => ^expected} | _] = body["messages"]
  end

  defp assert_body_keys(body, present, absent) do
    for key <- present do
      assert Map.has_key?(body, key),
             "expected body key #{inspect(key)} in #{inspect(Map.keys(body))}"
    end

    for key <- absent do
      refute Map.has_key?(body, key), "unexpected body key #{inspect(key)}"
    end
  end

  defp observe_buffered(row, opts) do
    request = buffered_request(row, opts)

    case row.observe do
      :api_version_query ->
        request
        |> ReqLLM.HTTP.Request.build_uri()
        |> Map.fetch!(:query)
        |> URI.decode_query()
        |> Map.get("api-version")

      :region_host ->
        request |> ReqLLM.HTTP.Request.build_uri() |> Map.fetch!(:host) |> region_from_host()

      {:body, key} ->
        buffered_body(request)[key]
    end
  end

  defp observe_stream(row, opts) do
    assert {:ok, %ReqLLM.HTTP.Request{} = stream_request} =
             row.module.prepare_request(
               :chat,
               model(row.model),
               context(),
               Keyword.put(opts, :stream, true)
             )

    case row.observe do
      :api_version_query ->
        stream_request
        |> ReqLLM.HTTP.Request.build_uri()
        |> Map.fetch!(:query)
        |> URI.decode_query()
        |> Map.get("api-version")

      :region_host ->
        stream_request
        |> ReqLLM.HTTP.Request.build_uri()
        |> Map.fetch!(:host)
        |> region_from_host()

      {:body, key} ->
        buffered_body(stream_request)[key]
    end
  end

  defp region_from_host("bedrock-runtime." <> rest), do: rest |> String.split(".") |> hd()

  defp openai_chat_body(message) do
    %{
      "id" => "chatcmpl-contract",
      "model" => "contract-model",
      "system_fingerprint" => "fp-contract",
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "content_filter"}],
      "usage" => %{
        "prompt_tokens" => 3,
        "completion_tokens" => 5,
        "total_tokens" => 8,
        "completion_tokens_details" => %{"reasoning_tokens" => 2}
      }
    }
  end

  defp decode_openai_chat(target) do
    body =
      openai_chat_body(%{
        "role" => "assistant",
        "content" => "Hi there",
        "reasoning_content" => "Thinking"
      })

    decode_openai_chat(target, body, :chat)
  end

  defp decode_openai_chat(target, body, operation) do
    {module, request} = openai_chat_request(target)

    request =
      request
      |> ReqLLM.HTTP.Request.merge_options(operation: operation)
      |> ReqLLM.HTTP.Request.put_private(:operation, operation)

    assert {:ok, %ReqLLM.Response{} = response} =
             module.decode_response(request, ReqLLM.HTTP.Response.new(status: 200, body: body))

    response
  end

  defp openai_chat_request(:bedrock) do
    {AmazonBedrock,
     buffered_request(
       %{module: AmazonBedrock, model: {:amazon_bedrock, "openai.gpt-oss-120b", []}},
       @mantle_opts
     )}
  end

  defp openai_chat_request(:google_vertex) do
    {GoogleVertex,
     buffered_request(
       %{
         module: GoogleVertex,
         model:
           {:google_vertex, "meta/llama-3.3-70b-instruct-maas", [extra: %{family: "llama-3.3"}]}
       },
       @vertex_opts
     )}
  end

  defp openai_chat_request(:azure) do
    {Azure, buffered_request(%{module: Azure, model: {:azure, "gpt-4o", []}}, @azure_opts)}
  end
end

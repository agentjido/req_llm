defmodule ReqLLM.Providers.ContractTest do
  use ExUnit.Case, async: true

  @contracts [
    {ReqLLM.Providers.AIAPINetwork, :aiapi_network, "https://api.aiapi.network/v1", "AI_API_KEY"},
    {ReqLLM.Providers.AlibabaCN, :alibaba_cn, "https://dashscope.aliyuncs.com/compatible-mode/v1",
     "DASHSCOPE_API_KEY"},
    {ReqLLM.Providers.Alibaba, :alibaba, "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
     "DASHSCOPE_API_KEY"},
    {ReqLLM.Providers.AmazonBedrock, :amazon_bedrock,
     "https://bedrock-runtime.{region}.amazonaws.com", "AWS_ACCESS_KEY_ID"},
    {ReqLLM.Providers.Anthropic, :anthropic, "https://api.anthropic.com", "ANTHROPIC_API_KEY"},
    {ReqLLM.Providers.AtlasCloud, :atlascloud, "https://api.atlascloud.ai/v1",
     "ATLASCLOUD_API_KEY"},
    {ReqLLM.Providers.AtmoRouter, :atmorouter, "https://atmorouter.dev/v1", "ATMOROUTER_API_KEY"},
    {ReqLLM.Providers.BF16, :bf16, "https://api.bf16.ai/v1", "BF16_API_KEY"},
    {ReqLLM.Providers.CheaperInference, :cheaperinference, "https://api.cheaperinference.com/v1",
     "CHEAPERINFERENCE_API_KEY"},
    {ReqLLM.Providers.Cohere, :cohere, "https://api.cohere.com", "COHERE_API_KEY"},
    {ReqLLM.Providers.Deepseek, :deepseek, "https://api.deepseek.com", "DEEPSEEK_API_KEY"},
    {ReqLLM.Providers.FireworksAI, :fireworks_ai, "https://api.fireworks.ai/inference/v1",
     "FIREWORKS_API_KEY"},
    {ReqLLM.Providers.GitHubCopilot, :github_copilot, "https://api.githubcopilot.com",
     "COPILOT_GITHUB_TOKEN"},
    {ReqLLM.Providers.Google, :google, "https://generativelanguage.googleapis.com/v1beta",
     "GOOGLE_API_KEY"},
    {ReqLLM.Providers.Groq, :groq, "https://api.groq.com/openai/v1", "GROQ_API_KEY"},
    {ReqLLM.Providers.HaryAI, :haryai, "https://api.haryai.com/v1", "HARYAI_API_KEY"},
    {ReqLLM.Providers.Hopscotch, :hopscotch, "https://api.hopscotchlabs.ai/v1",
     "HOPSCOTCH_API_KEY"},
    {ReqLLM.Providers.Loopling, :loopling, "https://loopling.ai/v1", "LOOPLING_API_KEY"},
    {ReqLLM.Providers.Meta, :meta, "https://api.meta.ai/v1", "MODEL_API_KEY"},
    {ReqLLM.Providers.Minimax, :minimax, "https://api.minimax.io/v1", "MINIMAX_API_KEY"},
    {ReqLLM.Providers.Mistral, :mistral, "https://api.mistral.ai/v1", "MISTRAL_API_KEY"},
    {ReqLLM.Providers.NearAI, :nearai, "https://cloud-api.near.ai/v1", "NEARAI_API_KEY"},
    {ReqLLM.Providers.OpenAICodex, :openai_codex, "https://chatgpt.com/backend-api", nil},
    {ReqLLM.Providers.OpenAI, :openai, "https://api.openai.com/v1", "OPENAI_API_KEY"},
    {ReqLLM.Providers.OpenRouter, :openrouter, "https://openrouter.ai/api/v1",
     "OPENROUTER_API_KEY"},
    {ReqLLM.Providers.Straitly, :straitly, "https://api.straitly.ai/v1", "STRAITLY_API_KEY"},
    {ReqLLM.Providers.Superlinked, :superlinked, "https://api.superlinked.com/v1", "SIE_API_KEY"},
    {ReqLLM.Providers.Telnyx, :telnyx, "https://api.telnyx.com/v2/ai/openai", "TELNYX_API_KEY"},
    {ReqLLM.Providers.TrustedRouter, :trustedrouter, "https://api.trustedrouter.com/v1",
     "TRUSTEDROUTER_API_KEY"},
    {ReqLLM.Providers.UberLLM, :uberllm, "https://api.martllm.com/v1", "UBERLLM_API_KEY"},
    {ReqLLM.Providers.Venice, :venice, "https://api.venice.ai/api/v1", "VENICE_API_KEY"},
    {ReqLLM.Providers.VLLM, :vllm, "http://localhost:8000/v1", "OPENAI_API_KEY"},
    {ReqLLM.Providers.XAI, :xai, "https://api.x.ai/v1", "XAI_API_KEY"},
    {ReqLLM.Providers.Zenmux, :zenmux, "https://zenmux.ai/api/v1", "ZENMUX_API_KEY"}
  ]

  @openai_compatible_contracts [
    {ReqLLM.Providers.AIAPINetwork, :aiapi_network, "deepseek-v4.1-flash",
     "https://api.aiapi.network/v1"},
    {ReqLLM.Providers.Alibaba, :alibaba, "qwen-plus",
     "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"},
    {ReqLLM.Providers.AlibabaCN, :alibaba_cn, "qwen-plus",
     "https://dashscope.aliyuncs.com/compatible-mode/v1"},
    {ReqLLM.Providers.AtlasCloud, :atlascloud, "qwen/qwen3.5-flash",
     "https://api.atlascloud.ai/v1"},
    {ReqLLM.Providers.AtmoRouter, :atmorouter, "zai/glm-5.4", "https://atmorouter.dev/v1"},
    {ReqLLM.Providers.BF16, :bf16, "deepseek/deepseek-v4.1-flash-uncensored",
     "https://api.bf16.ai/v1"},
    {ReqLLM.Providers.CheaperInference, :cheaperinference, "gpt-5.4-mini",
     "https://api.cheaperinference.com/v1"},
    {ReqLLM.Providers.Deepseek, :deepseek, "deepseek-chat", "https://api.deepseek.com"},
    {ReqLLM.Providers.FireworksAI, :fireworks_ai,
     "accounts/fireworks/models/llama-v3p1-8b-instruct", "https://api.fireworks.ai/inference/v1"},
    {ReqLLM.Providers.Groq, :groq, "llama-3.1-8b-instant", "https://api.groq.com/openai/v1"},
    {ReqLLM.Providers.HaryAI, :haryai, "deepseek-flash", "https://api.haryai.com/v1"},
    {ReqLLM.Providers.Hopscotch, :hopscotch, "z-ai/glm-5.3", "https://api.hopscotchlabs.ai/v1"},
    {ReqLLM.Providers.Minimax, :minimax, "MiniMax-M2.1", "https://api.minimax.io/v1"},
    {ReqLLM.Providers.Mistral, :mistral, "mistral-small", "https://api.mistral.ai/v1"},
    {ReqLLM.Providers.NearAI, :nearai, "openai/gpt-oss-120b", "https://cloud-api.near.ai/v1"},
    {ReqLLM.Providers.OpenAI, :openai, "gpt-4-turbo", "https://api.openai.com/v1"},
    {ReqLLM.Providers.OpenRouter, :openrouter, "openai/gpt-4", "https://openrouter.ai/api/v1"},
    {ReqLLM.Providers.Straitly, :straitly, "claude-sonnet-5-5", "https://api.straitly.ai/v1"},
    {ReqLLM.Providers.Superlinked, :superlinked, "Qwen/Qwen3.5-4B",
     "https://api.superlinked.com/v1"},
    {ReqLLM.Providers.Telnyx, :telnyx, "zai-org/GLM-5.3-Flash",
     "https://api.telnyx.com/v2/ai/openai"},
    {ReqLLM.Providers.TrustedRouter, :trustedrouter, "deepseek/deepseek-v4-flash",
     "https://api.trustedrouter.com/v1"},
    {ReqLLM.Providers.UberLLM, :uberllm, "deepseek/deepseek-v4.1-flash",
     "https://api.martllm.com/v1"},
    {ReqLLM.Providers.Venice, :venice, "venice-uncensored", "https://api.venice.ai/api/v1"},
    {ReqLLM.Providers.VLLM, :vllm, "test-model", "http://localhost:8000/v1"},
    {ReqLLM.Providers.XAI, :xai, "grok-3", "https://api.x.ai/v1"},
    {ReqLLM.Providers.Zenmux, :zenmux, "openai/gpt-4o", "https://zenmux.ai/api/v1"}
  ]

  @unsupported_operation_contracts [
    {ReqLLM.Providers.Mistral, :mistral, "mistral-small", :unsupported, "Hello", false},
    {ReqLLM.Providers.Meta, :meta, "llama", :embedding, "Hello", false},
    {ReqLLM.Providers.Cohere, :cohere, "rerank-v3.5", :chat, %{}, false},
    {ReqLLM.Providers.Google, :google, "gemini-1.5-flash", :unsupported_operation, "Hello", true},
    {ReqLLM.Providers.Groq, :groq, "llama-3.1-8b-instant", :unsupported, "Hello", true},
    {ReqLLM.Providers.Deepseek, :deepseek, "deepseek-chat", :unsupported, "Hello", false},
    {ReqLLM.Providers.OpenRouter, :openrouter, "openai/gpt-4", :moderation, "Hello", true},
    {ReqLLM.Providers.OpenAI, :openai, "gpt-4o", :unsupported, "Hello", false}
  ]

  @provider_mismatch_contracts [
    {ReqLLM.Providers.Alibaba, :alibaba},
    {ReqLLM.Providers.AlibabaCN, :alibaba_cn},
    {ReqLLM.Providers.Venice, :venice},
    {ReqLLM.Providers.XAI, :xai}
  ]

  @object_token_limit_contracts [
    {ReqLLM.Providers.Google, :google, "google:gemini-1.5-flash"},
    {ReqLLM.Providers.Groq, :groq, "groq:llama-3.1-8b-instant"},
    {ReqLLM.Providers.OpenRouter, :openrouter, "openrouter:openai/gpt-4"}
  ]

  @api_error_contracts [
    {ReqLLM.Providers.Anthropic, :anthropic, 401,
     %{
       "type" => "error",
       "error" => %{"type" => "authentication_error", "message" => "Invalid API key"}
     }, :id, "claude-sonnet-4-5-20250929", nil, "Anthropic API error"},
    {ReqLLM.Providers.Google, :google, 400,
     %{
       "error" => %{
         "code" => 400,
         "message" => "Invalid API key",
         "status" => "INVALID_ARGUMENT"
       }
     }, :id, "gemini-1.5-flash", nil, "Google API error"},
    {ReqLLM.Providers.Groq, :groq, 401,
     %{
       "error" => %{
         "message" => "Invalid API key",
         "type" => "authentication_error",
         "code" => "invalid_api_key"
       }
     }, :id, "llama-3.1-8b-instant", nil, "OpenAI API error"},
    {ReqLLM.Providers.OpenAI, :openai, 401,
     %{
       "error" => %{
         "message" => "Invalid API key provided",
         "type" => "invalid_request_error",
         "code" => "invalid_api_key"
       }
     }, :model, "gpt-4o", nil, "OpenAI API error"},
    {ReqLLM.Providers.OpenRouter, :openrouter, 401,
     %{
       "error" => %{
         "message" => "Invalid API key",
         "type" => "authentication_error",
         "code" => "invalid_api_key"
       }
     }, :id, "openai/gpt-4", "openrouter:openai/gpt-4", "Openrouter API error"}
  ]

  test "providers expose their configured identity" do
    for {provider, provider_id, base_url, env_key} <- @contracts do
      assert provider.provider_id() == provider_id, "#{provider_id}: provider_id"
      assert provider.base_url() == base_url, "#{provider_id}: base_url"

      if env_key do
        assert default_env_key(provider) == env_key, "#{provider_id}: default_env_key"
      else
        refute function_exported?(provider, :default_env_key, 0),
               "#{provider_id}: default_env_key/0 should not be exported"
      end
    end
  end

  test "providers keep provider options separate and extend the core schema" do
    for {provider, provider_id, _base_url, _env_key} <- @contracts do
      provider_keys = provider.provider_schema().schema |> Keyword.keys()
      core_keys = ReqLLM.Provider.Options.generation_schema().schema |> Keyword.keys()
      overlap = MapSet.intersection(MapSet.new(provider_keys), MapSet.new(core_keys))

      assert MapSet.size(overlap) == 0,
             "#{provider_id}: schema overlap detected: #{inspect(MapSet.to_list(overlap))}"

      extended_keys = provider.provider_extended_generation_schema().schema |> Keyword.keys()
      expected_keys = Enum.uniq(core_keys ++ provider_keys)
      missing_keys = expected_keys -- extended_keys

      assert missing_keys == [],
             "#{provider_id}: extended provider schema is missing keys: #{inspect(missing_keys)}"
    end
  end

  test "OpenAI-compatible providers wire chat requests" do
    for {provider, provider_id, model_id, base_url} <- @openai_compatible_contracts do
      model = compatible_model(provider_id, model_id)
      result = provider.prepare_request(:chat, model, "Hello", temperature: 0.7)

      assert match?({:ok, %Req.Request{}}, result), "#{provider_id}: #{inspect(result)}"
      {:ok, request} = result
      assert request.method == :post, "#{provider_id}: method"
      assert request.url.path == "/chat/completions", "#{provider_id}: path"
      assert request.options[:base_url] == base_url, "#{provider_id}: base_url"

      override =
        provider.prepare_request(:chat, model, "Hello", base_url: "https://proxy.example.com/v1")

      assert match?({:ok, _}, override), "#{provider_id}: #{inspect(override)}"
      {:ok, overridden} = override

      assert overridden.options[:base_url] == "https://proxy.example.com/v1",
             "#{provider_id}: base_url override"
    end
  end

  test "OpenAI-compatible providers wire authentication and pipeline steps" do
    for {provider, provider_id, model_id, _base_url} <- @openai_compatible_contracts do
      model = compatible_model(provider_id, model_id)

      request =
        provider.attach(Req.new(), model,
          api_key: "contract-key",
          temperature: 0.5,
          max_tokens: 50
        )

      assert request.headers["authorization"] == ["Bearer contract-key"],
             "#{provider_id}: authorization header"

      assert request.options[:model] == model.model, "#{provider_id}: model"
      assert request.options[:temperature] == 0.5, "#{provider_id}: temperature"
      assert request.options[:max_tokens] == 50, "#{provider_id}: max_tokens"

      assert :llm_encode_body in Keyword.keys(request.request_steps),
             "#{provider_id}: request steps"

      assert :llm_decode_response in Keyword.keys(request.response_steps),
             "#{provider_id}: response steps"
    end
  end

  test "OpenAI-compatible providers wire request and response codecs" do
    for {provider, provider_id, model_id, _base_url} <- @openai_compatible_contracts do
      model = compatible_model(provider_id, model_id)

      request = %Req.Request{
        options: [
          context: ReqLLM.ProviderCase.context_fixture(),
          model: model.model,
          stream: false,
          temperature: 0.7
        ]
      }

      encoded = provider.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded)

      assert is_binary(IO.iodata_to_binary(ReqLLM.Test.Helpers.json_iodata(encoded))),
             "#{provider_id}: encoded body"

      ReqLLM.ProviderCase.assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(encoded))
      assert body["model"] == model_id, "#{provider_id}: body model"

      assert match?([%{"role" => "system"}, %{"role" => "user"}], body["messages"]),
             "#{provider_id}: #{inspect(body["messages"])}"

      assert body["stream"] == false, "#{provider_id}: body stream"
      assert body["temperature"] == 0.7, "#{provider_id}: body temperature"
      refute Map.has_key?(body, "tools"), "#{provider_id}: body tools"

      response = %Req.Response{
        status: 200,
        body:
          ReqLLM.ProviderCase.openai_format_json_fixture(
            model: model_id,
            content: "contract response"
          )
      }

      request = %Req.Request{
        options: [
          context: ReqLLM.ProviderCase.context_fixture(),
          model: model_id,
          operation: :chat
        ]
      }

      {_request, decoded} = provider.decode_response({request, response})

      assert match?(%ReqLLM.Response{}, decoded.body),
             "#{provider_id}: #{inspect(decoded.body)}"

      response = decoded.body
      assert is_binary(response.id), "#{provider_id}: response id"
      assert response.model == model_id, "#{provider_id}: response model"
      assert response.stream? == false, "#{provider_id}: response stream?"
      assert response.message.role == :assistant, "#{provider_id}: message role"
      assert response.finish_reason == :stop, "#{provider_id}: finish_reason"
      assert ReqLLM.Response.text(response) == "contract response", "#{provider_id}: text"
      assert response.usage.input_tokens == 10, "#{provider_id}: input_tokens"
      assert response.usage.output_tokens == 8, "#{provider_id}: output_tokens"
      assert response.usage.total_tokens == 18, "#{provider_id}: total_tokens"
      assert length(response.context.messages) == 3, "#{provider_id}: context messages"
    end
  end

  test "OpenAI-compatible providers encode tools and tool choice" do
    for {provider, provider_id, model_id, _base_url} <- @openai_compatible_contracts do
      model = compatible_model(provider_id, model_id)

      tool =
        ReqLLM.Tool.new!(
          name: "contract_tool",
          description: "A contract tool",
          parameter_schema: [name: [type: :string, required: true]],
          callback: fn _ -> {:ok, "result"} end
        )

      request = %Req.Request{
        options: [
          context: ReqLLM.ProviderCase.context_fixture(),
          model: model.model,
          stream: false,
          tools: [tool]
        ]
      }

      encoded = provider.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded)

      ReqLLM.ProviderCase.assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(encoded))
      refute Map.has_key?(body, "tool_choice"), "#{provider_id}: unexpected tool_choice"

      assert match?(
               [
                 %{
                   "type" => "function",
                   "function" => %{
                     "name" => "contract_tool",
                     "description" => "A contract tool",
                     "parameters" => %{
                       "type" => "object",
                       "properties" => %{"name" => %{"type" => "string"}},
                       "required" => ["name"]
                     }
                   }
                 }
               ],
               body["tools"]
             ),
             "#{provider_id}: #{inspect(body["tools"])}"

      chosen_request = %{
        request
        | options:
            Keyword.put(request.options, :tool_choice, %{
              type: "function",
              function: %{name: "contract_tool"}
            })
      }

      chosen_body =
        chosen_request
        |> provider.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert chosen_body["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "contract_tool"}
             },
             "#{provider_id}: tool_choice"
    end
  end

  test "OpenAI-compatible providers extract usage" do
    for {provider, provider_id, model_id, _base_url} <- @openai_compatible_contracts do
      model = compatible_model(provider_id, model_id)

      usage = %{
        "prompt_tokens" => 10,
        "completion_tokens" => 20,
        "total_tokens" => 30
      }

      result = provider.extract_usage(%{"usage" => usage}, model)

      assert match?({:ok, _}, result), "#{provider_id}: #{inspect(result)}"
      {:ok, extracted} = result

      for {key, value} <- usage do
        assert extracted[key] == value, "#{provider_id}: usage #{key}"
      end

      assert provider.extract_usage(%{"choices" => []}, model) == {:error, :no_usage_found},
             "#{provider_id}: missing usage"

      for invalid <- ["invalid", nil, 123] do
        assert provider.extract_usage(invalid, model) == {:error, :invalid_body},
               "#{provider_id}: invalid body #{inspect(invalid)}"
      end
    end
  end

  test "uberllm uses MartLLM for catalog and explicit models" do
    provider = ReqLLM.Providers.UberLLM
    context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

    models = [
      ReqLLM.model!("uberllm:deepseek/deepseek-v4.1-flash"),
      ReqLLM.model!(%{provider: :uberllm, id: "example/uncataloged"})
    ]

    for model <- models,
        {request_opts, host} <- [
          {[], "api.martllm.com"},
          {[base_url: "https://api.uberllm.dev/v1"], "api.uberllm.dev"}
        ] do
      assert {:ok, request} = provider.prepare_request(:chat, model, context, request_opts)
      assert request.options[:base_url] == "https://#{host}/v1"

      assert {:ok, stream} = provider.attach_stream(model, context, request_opts, ReqLLM.Finch)
      assert stream.host == host
      assert stream.path == "/v1/chat/completions"
    end
  end

  for {provider, provider_id, model_id, operation, input, compiled_schema?} <-
        @unsupported_operation_contracts do
    @provider provider
    @provider_id provider_id
    @model_id model_id
    @operation operation
    @input input
    @compiled_schema? compiled_schema?

    test "#{provider_id} rejects unsupported operations" do
      model = %LLMDB.Model{
        id: @model_id,
        model: @model_id,
        provider_model_id: @model_id,
        provider: @provider_id,
        capabilities: %{chat: true, rerank: true}
      }

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               @provider.prepare_request(@operation, model, @input, [])

      assert error.parameter =~ "operation:"

      if @compiled_schema? do
        assert {:ok, schema} = ReqLLM.Schema.compile([])

        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = schema_error} =
                 @provider.prepare_request(@operation, model, @input, compiled_schema: schema)

        assert schema_error.parameter =~ "operation:"
      end
    end
  end

  for {provider, provider_id} <- @provider_mismatch_contracts do
    @provider provider

    test "#{provider_id} rejects a model from another provider" do
      wrong_model = %LLMDB.Model{id: "gpt-4", model: "gpt-4", provider: :openai}

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        @provider.attach(Req.new(), wrong_model, api_key: "contract-key")
      end
    end
  end

  for {provider, provider_id, model_spec} <- @object_token_limit_contracts do
    @provider provider
    @model_spec model_spec

    test "#{provider_id} normalizes object generation token limits" do
      assert {:ok, model} = ReqLLM.model(@model_spec)
      assert {:ok, schema} = ReqLLM.Schema.compile(value: [type: :integer])
      context = ReqLLM.ProviderCase.context_fixture()

      assert {:ok, low_limit_request} =
               @provider.prepare_request(:object, model, context,
                 max_tokens: 50,
                 compiled_schema: schema
               )

      assert low_limit_request.options[:max_tokens] == 200

      assert {:ok, default_limit_request} =
               @provider.prepare_request(:object, model, context, compiled_schema: schema)

      assert default_limit_request.options[:max_tokens] == model.limits.output

      assert {:ok, sufficient_limit_request} =
               @provider.prepare_request(:object, model, context,
                 max_tokens: 1000,
                 compiled_schema: schema
               )

      assert sufficient_limit_request.options[:max_tokens] == 1000
    end
  end

  defp compatible_model(provider_id, model_id) do
    %LLMDB.Model{
      id: model_id,
      model: model_id,
      provider_model_id: model_id,
      provider: provider_id,
      capabilities: %{chat: true, tools: %{enabled: true}},
      extra: %{wire: %{protocol: "openai_chat"}}
    }
  end

  defp private_for_model(nil), do: %{}
  defp private_for_model(model_spec), do: %{req_llm_model: ReqLLM.model!(model_spec)}
  defp default_env_key(provider), do: provider.default_env_key()

  for {provider, provider_id, status, body, model_option, model_id, private_model_spec, reason} <-
        @api_error_contracts do
    @provider provider
    @status status
    @body body
    @model_option model_option
    @model_id model_id
    @private_model_spec private_model_spec
    @reason reason

    test "#{provider_id} decodes non-success API responses" do
      private = private_for_model(@private_model_spec)

      request = %Req.Request{
        options:
          Keyword.put(
            [context: ReqLLM.ProviderCase.context_fixture()],
            @model_option,
            @model_id
          ),
        private: private
      }

      response = %Req.Response{status: @status, body: @body}

      assert {^request, %ReqLLM.Error.API.Response{} = error} =
               @provider.decode_response({request, response})

      assert error.status == @status
      assert error.reason == @reason
      assert error.response_body == @body
    end
  end
end

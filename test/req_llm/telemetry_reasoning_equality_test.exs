defmodule ReqLLM.TelemetryReasoningEqualityTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Telemetry

  defmodule ThirdPartyProvider do
    use ReqLLM.Provider,
      id: :telemetry_reasoning_third_party,
      default_base_url: "https://third-party.telemetry-reasoning.example/v1"
  end

  defmodule CustomOpenAIProvider do
    use ReqLLM.Provider,
      id: :openai,
      default_base_url: "https://custom-openai.telemetry-reasoning.example/v1"
  end

  defmodule ReferenceContract do
    @moduledoc false

    @openai_reasoning_providers [:openai, :groq, :openrouter, :xai]
    @thinking_toggle_providers [:zai, :zai_coder]
    @alibaba_providers [:alibaba, :alibaba_cn]

    def reasoning_contract_for(%LLMDB.Model{} = model, opts \\ [], request_source \\ nil) do
      Keyword.get(opts, :telemetry_reasoning_contract) ||
        request_reasoning_contract(request_source, model) ||
        reasoning_contract(model)
    end

    defp request_body_source(%Req.Request{body: body}), do: decode_json_body(body)

    defp decode_json_body(body) when is_binary(body) do
      case Jason.decode(body) do
        {:ok, decoded} -> decoded
        {:error, _} -> body
      end
    end

    defp decode_json_body(body) when is_list(body) do
      body
      |> IO.iodata_to_binary()
      |> decode_json_body()
    rescue
      ArgumentError -> body
    end

    defp decode_json_body(body), do: body

    defp request_reasoning_contract(%Req.Request{} = request, model) do
      request_contract_from_formatter(Req.Request.get_private(request, :formatter)) ||
        request_contract_from_model_family(model.provider, request.options[:model_family]) ||
        request_reasoning_contract(request_body_source(request), model)
    end

    defp request_reasoning_contract(body, %LLMDB.Model{provider: provider}) when is_map(body) do
      cond do
        provider in @openai_reasoning_providers and openai_reasoning_body?(body) ->
          :openai_effort

        provider == :azure and openai_reasoning_body?(body) ->
          :openai_or_thinking

        provider == :azure and anthropic_thinking_body?(body) ->
          :platform_anthropic

        provider == :anthropic and anthropic_thinking_body?(body) ->
          :anthropic_thinking

        provider == :google and google_reasoning_body?(body) ->
          :google_budget

        provider == :google_vertex and google_reasoning_body?(body) ->
          :google_budget

        provider == :google_vertex and anthropic_thinking_body?(body) ->
          :platform_anthropic

        provider == :amazon_bedrock and anthropic_thinking_body?(body) ->
          :platform_anthropic

        provider in @alibaba_providers and alibaba_reasoning_body?(body) ->
          :alibaba_thinking

        provider in @thinking_toggle_providers and thinking_toggle_body?(body) ->
          :thinking_toggle

        provider == :zenmux and zenmux_reasoning_body?(body) ->
          :zenmux_reasoning

        true ->
          nil
      end
    end

    defp request_reasoning_contract(_request_source, _model), do: nil

    defp request_contract_from_formatter(ReqLLM.Providers.Azure.OpenAI), do: :openai_or_thinking

    defp request_contract_from_formatter(ReqLLM.Providers.Azure.Anthropic),
      do: :platform_anthropic

    defp request_contract_from_formatter(ReqLLM.Providers.GoogleVertex.Gemini), do: :google_budget

    defp request_contract_from_formatter(ReqLLM.Providers.GoogleVertex.Anthropic),
      do: :platform_anthropic

    defp request_contract_from_formatter(ReqLLM.Providers.AmazonBedrock.Anthropic),
      do: :platform_anthropic

    defp request_contract_from_formatter(_formatter), do: nil

    defp request_contract_from_model_family(:azure, family)
         when family in ["gpt", "text-embedding", "o1", "o3", "o4", "deepseek", "mai-ds"] do
      :openai_or_thinking
    end

    defp request_contract_from_model_family(:azure, "claude"), do: :platform_anthropic
    defp request_contract_from_model_family(:google_vertex, "gemini"), do: :google_budget
    defp request_contract_from_model_family(:google_vertex, "claude"), do: :platform_anthropic
    defp request_contract_from_model_family(:amazon_bedrock, "anthropic"), do: :platform_anthropic
    defp request_contract_from_model_family(:amazon_bedrock, :converse), do: nil
    defp request_contract_from_model_family(_provider, _family), do: nil

    defp openai_reasoning_body?(body) do
      not is_nil(fetch_value(body, :reasoning, :effort)) or
        not is_nil(fetch_value(body, :reasoning_effort))
    end

    defp anthropic_thinking_body?(body) do
      not is_nil(fetch_value(body, :thinking, :type)) or
        not is_nil(fetch_value(body, :thinking, :budget_tokens)) or
        not is_nil(fetch_value(body, :additionalModelRequestFields, :thinking, :type)) or
        not is_nil(fetch_value(body, :additionalModelRequestFields, :thinking, :budget_tokens)) or
        not is_nil(fetch_value(body, :additional_model_request_fields, :thinking, :type)) or
        not is_nil(fetch_value(body, :additional_model_request_fields, :thinking, :budget_tokens))
    end

    defp google_reasoning_body?(body) do
      not is_nil(fetch_value(body, :generationConfig, :thinkingConfig, :thinkingBudget)) or
        not is_nil(fetch_value(body, :thinkingConfig, :thinkingBudget)) or
        not is_nil(fetch_value(body, :generationConfig, :thinkingConfig, :thinkingLevel)) or
        not is_nil(fetch_value(body, :thinkingConfig, :thinkingLevel))
    end

    defp alibaba_reasoning_body?(body) do
      not is_nil(fetch_value(body, :enable_thinking)) or
        not is_nil(fetch_value(body, :thinking_budget))
    end

    defp thinking_toggle_body?(body) do
      not is_nil(fetch_value(body, :thinking, :type))
    end

    defp zenmux_reasoning_body?(body) do
      not is_nil(fetch_value(body, :reasoning, :enable)) or
        not is_nil(fetch_value(body, :reasoning, :depth)) or
        not is_nil(fetch_value(body, :reasoning_effort))
    end

    defp reasoning_contract(%LLMDB.Model{provider: provider})
         when provider in @openai_reasoning_providers do
      :openai_effort
    end

    defp reasoning_contract(%LLMDB.Model{provider: provider})
         when provider in @thinking_toggle_providers do
      :thinking_toggle
    end

    defp reasoning_contract(%LLMDB.Model{provider: provider})
         when provider in @alibaba_providers do
      :alibaba_thinking
    end

    defp reasoning_contract(%LLMDB.Model{provider: :anthropic}), do: :anthropic_thinking
    defp reasoning_contract(%LLMDB.Model{provider: :google}), do: :google_budget
    defp reasoning_contract(%LLMDB.Model{provider: :zenmux}), do: :zenmux_reasoning
    defp reasoning_contract(%LLMDB.Model{provider: :zai_coding_plan}), do: :thinking_toggle

    defp reasoning_contract(%LLMDB.Model{provider: :azure} = model) do
      case hosted_model_family(model) do
        :claude -> :platform_anthropic
        :openai -> :openai_or_thinking
        _ -> :unsupported
      end
    end

    defp reasoning_contract(%LLMDB.Model{provider: :google_vertex} = model) do
      case hosted_model_family(model) do
        :claude -> :platform_anthropic
        :gemini -> :google_budget
        _ -> :unsupported
      end
    end

    defp reasoning_contract(%LLMDB.Model{provider: :amazon_bedrock} = model) do
      case hosted_model_family(model) do
        :claude -> :platform_anthropic
        _ -> :unsupported
      end
    end

    defp reasoning_contract(_model), do: :unsupported

    defp hosted_model_family(%LLMDB.Model{} = model) do
      extra_family = hosted_extra_family(model)
      model_id = model.provider_model_id || model.id || ""

      cond do
        extra_family == :claude -> :claude
        extra_family == :gemini -> :gemini
        extra_family == :openai -> :openai
        String.starts_with?(model_id, "claude-") -> :claude
        String.starts_with?(model_id, "anthropic.claude") -> :claude
        String.starts_with?(model_id, "gemini-") -> :gemini
        String.starts_with?(model_id, "o1") -> :openai
        String.starts_with?(model_id, "o3") -> :openai
        String.starts_with?(model_id, "o4") -> :openai
        String.starts_with?(model_id, "gpt-") -> :openai
        String.starts_with?(model_id, "text-embedding") -> :openai
        String.starts_with?(model_id, "deepseek") -> :openai
        String.starts_with?(model_id, "mai-ds") -> :openai
        true -> :unknown
      end
    end

    defp hosted_extra_family(%LLMDB.Model{} = model) do
      extra_family =
        get_in(model, [Access.key(:extra, %{}), :family]) ||
          get_in(model, [Access.key(:extra, %{}), "family"])

      cond do
        is_binary(extra_family) and String.starts_with?(extra_family, "claude") ->
          :claude

        is_binary(extra_family) and String.starts_with?(extra_family, "gemini") ->
          :gemini

        is_binary(extra_family) and
            (String.starts_with?(extra_family, "gpt") or
               String.starts_with?(extra_family, "o1") or
               String.starts_with?(extra_family, "o3") or
               String.starts_with?(extra_family, "o4") or
               String.starts_with?(extra_family, "deepseek") or
               String.starts_with?(extra_family, "mai-ds")) ->
          :openai

        true ->
          :unknown
      end
    end

    defp fetch_value(data, key) do
      cond do
        is_map(data) ->
          cond do
            Map.has_key?(data, key) -> Map.get(data, key)
            Map.has_key?(data, Atom.to_string(key)) -> Map.get(data, Atom.to_string(key))
            true -> nil
          end

        Keyword.keyword?(data) ->
          Keyword.get(data, key)

        true ->
          nil
      end
    end

    defp fetch_value(data, key1, key2) do
      data
      |> fetch_value(key1)
      |> fetch_value(key2)
    end

    defp fetch_value(data, key1, key2, key3) do
      data
      |> fetch_value(key1)
      |> fetch_value(key2)
      |> fetch_value(key3)
    end
  end

  @reasoning_providers [
    :openai,
    :groq,
    :openrouter,
    :xai,
    :zai,
    :zai_coder,
    :zai_coding_plan,
    :alibaba,
    :alibaba_cn,
    :anthropic,
    :google,
    :zenmux,
    :azure,
    :google_vertex,
    :amazon_bedrock
  ]

  @formatters [
    nil,
    ReqLLM.Providers.Azure.OpenAI,
    ReqLLM.Providers.Azure.Anthropic,
    ReqLLM.Providers.Azure.ResponsesAPI,
    ReqLLM.Providers.GoogleVertex.Gemini,
    ReqLLM.Providers.GoogleVertex.Anthropic,
    ReqLLM.Providers.GoogleVertex.OpenAICompat,
    ReqLLM.Providers.AmazonBedrock.Anthropic,
    ReqLLM.Providers.AmazonBedrock.Converse,
    ReqLLM.Providers.OpenAI,
    :not_a_module
  ]

  @model_families [
    nil,
    "gpt",
    "text-embedding",
    "o1",
    "o3",
    "o4",
    "deepseek",
    "mai-ds",
    "claude",
    "gemini",
    "anthropic",
    "meta",
    "llama",
    :converse,
    :claude
  ]

  @bodies [
    %{},
    %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]},
    %{"reasoning_effort" => "high"},
    %{"reasoning_effort" => "none"},
    %{"reasoning" => %{"effort" => "low"}},
    %{reasoning_effort: :medium},
    %{"thinking" => %{"type" => "enabled", "budget_tokens" => 1024}},
    %{"thinking" => %{"type" => "disabled"}},
    %{"thinking" => %{"type" => "adaptive"}, "output_config" => %{"effort" => "high"}},
    %{"thinking" => %{"budget_tokens" => 0}},
    %{thinking: %{type: "enabled"}},
    %{"additionalModelRequestFields" => %{"thinking" => %{"type" => "enabled"}}},
    %{"additionalModelRequestFields" => %{"thinking" => %{"budget_tokens" => 2048}}},
    %{additional_model_request_fields: %{thinking: %{type: "disabled"}}},
    %{additional_model_request_fields: %{thinking: %{budget_tokens: 1}}},
    %{"generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 1024}}},
    %{"generationConfig" => %{"thinkingConfig" => %{"thinkingLevel" => "low"}}},
    %{"thinkingConfig" => %{"thinkingBudget" => 0}},
    %{"thinkingConfig" => %{"thinkingLevel" => "high"}},
    %{"enable_thinking" => true},
    %{"enable_thinking" => false},
    %{"thinking_budget" => 512},
    %{"reasoning" => %{"enable" => true}},
    %{"reasoning" => %{"depth" => "high"}},
    %{"reasoning_effort" => "low", "thinking" => %{"type" => "enabled"}},
    %{
      "generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 64}},
      "thinking" => %{"type" => "enabled"}
    },
    %{"enable_thinking" => true, "thinking" => %{"type" => "enabled"}},
    %{"reasoning" => %{"enable" => false}, "reasoning_effort" => "high"},
    %{
      "reasoning_effort" => "high",
      "generationConfig" => %{"thinkingConfig" => %{"thinkingLevel" => "low"}},
      "enable_thinking" => true,
      "thinking" => %{"type" => "enabled"},
      "reasoning" => %{"depth" => "low"}
    }
  ]

  @formatter_bodies [
    %{},
    %{"reasoning_effort" => "high"},
    %{"thinking" => %{"type" => "enabled"}},
    %{"additionalModelRequestFields" => %{"thinking" => %{"budget_tokens" => 2048}}},
    %{"generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 1024}}},
    %{"enable_thinking" => true},
    %{"reasoning" => %{"depth" => "high"}},
    %{
      "reasoning_effort" => "high",
      "generationConfig" => %{"thinkingConfig" => %{"thinkingLevel" => "low"}},
      "thinking" => %{"type" => "enabled"}
    }
  ]

  @family_model_ids ["claude-sonnet-4-5", "gemini-2.5-pro", "gpt-4o", "meta.llama3"]

  @raw_bodies [
    nil,
    "not json",
    ~s({"reasoning_effort":"high"}),
    ["{", ~s("thinking":{"type":"enabled"}), "}"],
    42
  ]

  @hosted_model_ids [
    "claude-sonnet-4-5",
    "anthropic.claude-3-haiku",
    "us.anthropic.claude-3-haiku",
    "gemini-2.5-pro",
    "o1-mini",
    "o3",
    "o4-mini",
    "gpt-4o",
    "text-embedding-3-small",
    "deepseek-r1",
    "mai-ds-r1",
    "meta.llama3",
    "mistral-large",
    ""
  ]

  @extra_families [
    nil,
    "claude-3",
    "gemini-2",
    "gpt-4",
    "o1",
    "o3",
    "o4",
    "deepseek",
    "mai-ds",
    "llama"
  ]

  setup do
    {:ok, _provider_id} = ReqLLM.Providers.register(ThirdPartyProvider)
    on_exit(fn -> ReqLLM.Providers.unregister(:telemetry_reasoning_third_party) end)
    :ok
  end

  describe "model-level contract" do
    test "every catalog model resolves to the old contract" do
      models = LLMDB.models()
      assert length(models) > 1000

      for model <- models do
        assert_same(model, nil)
      end
    end

    test "every registered provider and hosted model family resolves to the old contract" do
      for model <- synthetic_models() do
        assert_same(model, nil)
      end
    end

    test "the explicit contract option still wins" do
      model = model(:openai, "gpt-4o", nil)
      opts = [telemetry_reasoning_contract: :zenmux_reasoning]

      for source <- [nil, %{"reasoning_effort" => "high"}, request(%{}, nil, "gpt")] do
        assert Telemetry.reasoning_contract_for(model, opts, source) == :zenmux_reasoning
      end
    end
  end

  describe "request-level contract" do
    test "every catalog model with every request body resolves to the old contract" do
      sources = Enum.flat_map(@bodies, &[&1, request(&1, nil, nil)]) ++ raw_sources()

      for model <- LLMDB.models(), source <- sources do
        assert_same(model, source)
      end
    end

    test "every formatter and model family of each provider resolves to the old contract" do
      requests = requests(@formatter_bodies)

      for model <- family_models(), request <- requests do
        assert_same(model, request)
      end
    end

    test "wrapper platform catalog models resolve to the old contract for each formatter and family" do
      requests = requests(@formatter_bodies)

      for provider <- [:azure, :google_vertex, :amazon_bedrock],
          model <- LLMDB.models(provider),
          request <- requests do
        assert_same(model, request)
      end
    end
  end

  describe "providers without a declaration" do
    test "a third-party provider gets the generic fallback and no new function" do
      functions = ThirdPartyProvider.__info__(:functions)
      refute Keyword.has_key?(functions, :resolved_reasoning_contract)
      refute Keyword.has_key?(functions, :resolved_request_reasoning_contract)

      assert {:ok, ThirdPartyProvider} = ReqLLM.provider(:telemetry_reasoning_third_party)

      requests = requests(@bodies)

      for model_id <- @family_model_ids,
          model = model(:telemetry_reasoning_third_party, model_id, nil) do
        assert Telemetry.reasoning_contract_for(model) == :unsupported
        assert_same(model, nil)

        for source <- @bodies ++ requests do
          assert_same(model, source)
        end
      end
    end

    test "a custom provider registered under a first-party id keeps the first-party reasoning contract" do
      {:ok, original_openai} = ReqLLM.Providers.get(:openai)
      {:ok, :openai} = ReqLLM.Providers.register(CustomOpenAIProvider)
      on_exit(fn -> {:ok, :openai} = ReqLLM.Providers.register(original_openai) end)

      assert {:ok, CustomOpenAIProvider} = ReqLLM.provider(:openai)

      model =
        LLMDB.Model.new!(%{
          id: "o3-mini",
          provider: :openai,
          capabilities: %{reasoning: %{enabled: true}}
        })

      assert Telemetry.reasoning_contract_for(model) == :openai_effort

      assert Telemetry.reasoning_contract_for(model, [], %{"reasoning_effort" => "high"}) ==
               :openai_effort

      handler_id = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:req_llm, :request, :start],
          &__MODULE__.forward_telemetry_event/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      context =
        Telemetry.new_context(model, [reasoning_effort: :high],
          operation: :chat,
          mode: :sync,
          transport: :req
        )

      assert context.reasoning_contract == :openai_effort
      assert context.requested_reasoning.requested_effort == :high

      started = Telemetry.start_request(context, %{"reasoning_effort" => "high"})
      assert started.reasoning_contract == :openai_effort
      assert started.requested_reasoning.requested_effort == :high
      assert started.effective_reasoning.effective_effort == :high

      assert_receive {:telemetry_start, metadata}
      assert metadata.reasoning.requested_effort == :high
      assert metadata.reasoning.effective_effort == :high
    end

    test "an unknown provider gets the generic fallback" do
      model = model(:telemetry_reasoning_unknown_provider, "claude-sonnet-4-5", nil)
      assert Telemetry.reasoning_contract_for(model) == :unsupported

      for body <- @bodies do
        assert_same(model, body)
        assert_same(model, request(body, ReqLLM.Providers.Azure.OpenAI, "claude"))
      end
    end

    test "only the first-party reasoning providers and wrapper formatters declare a contract" do
      for provider <- ReqLLM.Providers.list() do
        {:ok, provider_module} = ReqLLM.provider(provider)
        Code.ensure_loaded!(provider_module)

        assert function_exported?(provider_module, :resolved_reasoning_contract, 1) ==
                 provider in @reasoning_providers,
               "#{inspect(provider_module)} declaration does not match the old provider lists"
      end

      declaring_formatters =
        Enum.filter(@formatters, fn formatter ->
          is_atom(formatter) and Code.ensure_loaded?(formatter) and
            function_exported?(formatter, :resolved_reasoning_contract, 0)
        end)

      assert declaring_formatters == [
               ReqLLM.Providers.Azure.OpenAI,
               ReqLLM.Providers.Azure.Anthropic,
               ReqLLM.Providers.GoogleVertex.Gemini,
               ReqLLM.Providers.GoogleVertex.Anthropic,
               ReqLLM.Providers.AmazonBedrock.Anthropic
             ]
    end
  end

  def forward_telemetry_event(_event, _measurements, metadata, parent) do
    send(parent, {:telemetry_start, metadata})
  end

  defp assert_same(model, source) do
    expected = ReferenceContract.reasoning_contract_for(model, [], source)
    actual = Telemetry.reasoning_contract_for(model, [], source)

    assert actual == expected,
           "#{inspect(model.provider)}:#{inspect(model.id)} with #{inspect(source, limit: 8)}: " <>
             "expected #{inspect(expected)}, got #{inspect(actual)}"
  end

  defp synthetic_models do
    providers = Enum.uniq(ReqLLM.Providers.list() ++ @reasoning_providers)

    for provider <- providers,
        model_id <- @hosted_model_ids,
        extra_family <- @extra_families do
      model(provider, model_id, extra_family)
    end ++
      for provider <- [:azure, :google_vertex, :amazon_bedrock],
          extra_family <- @extra_families do
        provider
        |> model("unrelated-id", nil)
        |> Map.put(:extra, %{family: extra_family})
      end
  end

  defp family_models do
    for provider <- Enum.uniq(ReqLLM.Providers.list() ++ @reasoning_providers),
        model_id <- @family_model_ids do
      model(provider, model_id, nil)
    end
  end

  defp requests(bodies) do
    for formatter <- @formatters, family <- @model_families, body <- bodies do
      request(body, formatter, family)
    end
  end

  defp model(provider, model_id, nil) do
    LLMDB.Model.new!(%{id: model_id, provider: provider})
  end

  defp model(provider, model_id, extra_family) do
    LLMDB.Model.new!(%{id: model_id, provider: provider, extra: %{"family" => extra_family}})
  end

  defp request(body, formatter, model_family) do
    options = if is_nil(model_family), do: [], else: [model_family: model_family]

    [method: :post, url: "https://reasoning.example/v1", body: Jason.encode!(body)]
    |> Req.new()
    |> Req.Request.register_options([:model_family])
    |> Req.merge(options)
    |> put_formatter(formatter)
  end

  defp put_formatter(request, nil), do: request

  defp put_formatter(request, formatter),
    do: Req.Request.put_private(request, :formatter, formatter)

  defp raw_sources do
    Enum.flat_map(@raw_bodies, fn body ->
      [body, Req.new(method: :post, url: "https://reasoning.example/v1", body: body)]
    end)
  end
end

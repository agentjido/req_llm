defmodule ReqLLM.Provider.ResponseBuilderSelectionTest do
  @moduledoc """
  Proves that `ReqLLM.Provider.ResponseBuilder.for_model/1` selects the same
  builder after selection moved into the provider modules' internal
  `resolved_response_builder/1` declarations.

  `reference_for_model/1` is the closed provider list that `for_model/1` had
  before the move, with the Azure wire protocol correction. Each case compares the two results,
  including the raised exception where the old function raised.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.RequestPlan
  alias ReqLLM.Test.ProviderRegistration

  @declaring_modules %{
    anthropic: ReqLLM.Providers.Anthropic,
    azure: ReqLLM.Providers.Azure,
    google: ReqLLM.Providers.Google,
    minimax: ReqLLM.Providers.Minimax,
    reflection: ReqLLM.Providers.Reflection,
    xai: ReqLLM.Providers.XAI,
    meta: ReqLLM.Providers.Meta,
    amazon_bedrock: ReqLLM.Providers.AmazonBedrock,
    google_vertex: ReqLLM.Providers.GoogleVertex
  }

  defmodule OverridingProvider do
    use ReqLLM.Provider,
      id: :minimax,
      default_base_url: "https://overriding.response-builder.example/v1"
  end

  defmodule ThirdPartyProvider do
    use ReqLLM.Provider,
      id: :response_builder_third_party,
      default_base_url: "https://third-party.response-builder.example/v1"

    def resolved_response_builder(_model), do: ReqLLM.Providers.Anthropic.ResponseBuilder

    def resolved_response_builder(_model, _protocol),
      do: ReqLLM.Providers.Anthropic.ResponseBuilder
  end

  describe "for_model/1 agrees with the reference builder list" do
    test "for every model in the LLMDB catalog" do
      models = LLMDB.models()
      assert length(models) > 1_000

      normalized =
        for model <- models, {:ok, normalized} <- [ReqLLM.model(model)], do: normalized

      compared = models ++ normalized
      mismatches = for model <- compared, selection(model) != reference(model), do: model.id

      assert mismatches == []
      assert compared |> Enum.map(& &1.provider) |> Enum.uniq() |> length() > 20
    end

    test "for inline models that reach each old clause" do
      for spec <- inline_specs() do
        model = LLMDB.Model.new!(spec)

        assert selection(model) == reference(model),
               "#{inspect(spec)}: #{inspect(selection(model))} != #{inspect(reference(model))}"
      end
    end

    test "for values that are not models" do
      for value <- [nil, %{}, %{provider: :anthropic, id: "claude"}, "anthropic:claude"] do
        assert selection(value) == reference(value)
        assert ResponseBuilder.for_model(value) == ReqLLM.Provider.Defaults.ResponseBuilder
      end
    end

    test "raises where the old function raised" do
      raising =
        for spec <- inline_specs(),
            match?({:raised, _, _}, reference(LLMDB.Model.new!(spec))),
            do: spec.id

      assert raising == ["familyless", "us.familyless", ".leading-dot"]

      for id <- raising do
        model = LLMDB.Model.new!(%{provider: :amazon_bedrock, id: id})
        assert_raise ArgumentError, ~r/Unsupported model family/, fn -> for_model(model) end
      end
    end
  end

  describe "provider declarations" do
    test "exactly the first-party modules with a non-default builder declare one" do
      declaring =
        for {:ok, modules} <- [:application.get_key(:req_llm, :modules)],
            module <- modules,
            Code.ensure_loaded?(module),
            function_exported?(module, :resolved_response_builder, 1),
            into: %{},
            do: {module.provider_id(), module}

      assert declaring == @declaring_modules

      for {provider, module} <- @declaring_modules do
        assert {:ok, ^module} = ReqLLM.provider(provider)
      end
    end

    test "a custom provider registered under a first-party id keeps the first-party builder" do
      model = LLMDB.Model.new!(%{provider: :minimax, id: "MiniMax-M2"})
      :ok = ProviderRegistration.register_provider(OverridingProvider)
      assert {:ok, OverridingProvider} = ReqLLM.Providers.get(:minimax)
      assert_builder(model, OverridingProvider, ReqLLM.Providers.Minimax.ResponseBuilder)

      assert :ok = ReqLLM.Providers.unregister(:minimax)
      assert {:error, _} = ReqLLM.Providers.get(:minimax)
      assert for_model(model) == ReqLLM.Providers.Minimax.ResponseBuilder
    end

    test "a third-party module with the declaration name does not select a builder" do
      :ok = ProviderRegistration.register_provider(ThirdPartyProvider)
      assert {:ok, ThirdPartyProvider} = ReqLLM.Providers.get(:response_builder_third_party)
      model = LLMDB.Model.new!(%{provider: :response_builder_third_party, id: "model"})

      assert_builder(model, ThirdPartyProvider, ReqLLM.Provider.Defaults.ResponseBuilder)
      assert reference(model) == {:ok, ReqLLM.Provider.Defaults.ResponseBuilder}
    end
  end

  defp assert_builder(model, host, expected) do
    assert for_model(model) == expected
    input = %RequestPlan.Input{operation: :chat, model: model, input: "Hello", options: []}
    assert {:ok, plan} = RequestPlan.from_input(input, host, :stream)
    assert plan.provider_module == host
    assert plan.response_builder == expected
  end

  defp for_model(model), do: ResponseBuilder.for_model(model)

  defp selection(model), do: capture(fn -> ResponseBuilder.for_model(model) end)

  defp reference(model), do: capture(fn -> reference_for_model(model) end)

  defp capture(fun) do
    {:ok, fun.()}
  rescue
    error -> {:raised, error.__struct__, Exception.message(error)}
  end

  defp inline_specs do
    [
      %{provider: :anthropic, id: "claude-sonnet-4-5"},
      %{provider: :anthropic, id: "claude-x", extra: %{wire: %{protocol: "openai_responses"}}},
      %{provider: :google, id: "gemini-2.5-flash"},
      %{provider: :google, id: "gemini-x", extra: %{wire: %{protocol: "openai_responses"}}},
      %{provider: :minimax, id: "MiniMax-M2"},
      %{provider: :reflection, id: "reflection-model"},
      %{provider: :xai, id: "grok-4"},
      %{provider: :meta, id: "llama-4"},
      %{provider: :amazon_bedrock, id: "anthropic.claude-sonnet-4-5"},
      %{provider: :amazon_bedrock, id: "us.anthropic.claude-sonnet-4-5"},
      %{provider: :amazon_bedrock, id: "openai.gpt-5"},
      %{provider: :amazon_bedrock, id: "openai.gpt-oss-120b"},
      %{provider: :amazon_bedrock, id: "google.gemma-4-27b"},
      %{provider: :amazon_bedrock, id: "meta.llama3-70b"},
      %{provider: :amazon_bedrock, id: "mistral.mistral-large"},
      %{
        provider: :amazon_bedrock,
        id: "custom.responses-model",
        extra: %{provider: %{shape: "responses"}}
      },
      %{
        provider: :amazon_bedrock,
        id: "openai.chat-model",
        extra: %{provider: %{"shape" => "chat_completions"}}
      },
      %{
        provider: :amazon_bedrock,
        id: "meta.wire-model",
        extra: %{wire: %{protocol: "openai_responses"}}
      },
      %{
        provider: :amazon_bedrock,
        id: "contract.model",
        provider_model_id: "anthropic.claude-haiku-4-5"
      },
      %{provider: :amazon_bedrock, id: "arn:aws:bedrock:us-east-1:1:inference-profile/x"},
      %{provider: :amazon_bedrock, id: "familyless"},
      %{provider: :amazon_bedrock, id: "us.familyless"},
      %{provider: :amazon_bedrock, id: ".leading-dot"},
      %{provider: :google_vertex, id: "claude-haiku-4-5@20251001"},
      %{provider: :google_vertex, id: "custom-model", extra: %{family: "claude-4"}},
      %{provider: :google_vertex, id: "custom-model", extra: %{family: :claude}},
      %{provider: :google_vertex, id: "gemini-2.5-pro"},
      %{provider: :google_vertex, id: "mistral-large", provider_model_id: "claude-x"},
      %{provider: :google_vertex, id: "claude-x", provider_model_id: "gemini-x"},
      %{provider: :openai, id: "gpt-4o"},
      %{provider: :openai, id: "gpt-5", extra: %{wire: %{protocol: "openai_responses"}}},
      %{provider: :openai, id: "gpt-5", extra: %{wire: %{protocol: "openai_chat"}}},
      %{provider: :openai, id: "gpt-5", extra: %{"wire_protocol" => "openai_responses"}},
      %{
        provider: :openai_codex,
        id: "gpt-5-codex",
        extra: %{wire: %{protocol: "openai_codex_responses"}}
      },
      %{provider: :openai_codex, id: "gpt-5-codex"},
      %{provider: :azure, id: "gpt-5", extra: %{wire: %{protocol: "openai_responses"}}},
      %{provider: :azure, id: "claude-sonnet-4-5"},
      %{provider: :groq, id: "llama-3.3-70b"},
      %{provider: :not_registered_anywhere, id: "model"},
      %{
        provider: :not_registered_anywhere,
        id: "model",
        extra: %{wire: %{protocol: "openai_codex_responses"}}
      }
    ]
  end

  defp reference_for_model(%LLMDB.Model{provider: :azure, extra: extra}) do
    extra = extra || %{}

    protocol =
      get_in(extra, [:wire, :protocol]) || get_in(extra, ["wire", "protocol"]) ||
        extra[:wire_protocol] || extra["wire_protocol"]

    if protocol in ["openai_responses", "openai_codex_responses"],
      do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder,
      else: ReqLLM.Provider.Defaults.ResponseBuilder
  end

  defp reference_for_model(%LLMDB.Model{provider: :anthropic}),
    do: ReqLLM.Providers.Anthropic.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{provider: :google}),
    do: ReqLLM.Providers.Google.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{provider: :minimax}),
    do: ReqLLM.Providers.Minimax.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{provider: :reflection}),
    do: ReqLLM.Providers.Reflection.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{provider: :xai}), do: ReqLLM.Providers.XAI.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{provider: :meta}),
    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{provider: :amazon_bedrock} = model) do
    if ReqLLM.Providers.AmazonBedrock.mantle_wire(model) == :responses do
      ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder
    else
      ReqLLM.Provider.Defaults.ResponseBuilder
    end
  end

  defp reference_for_model(%LLMDB.Model{provider: :google_vertex} = model) do
    if vertex_claude_model?(model) do
      ReqLLM.Providers.Anthropic.ResponseBuilder
    else
      ReqLLM.Providers.Google.ResponseBuilder
    end
  end

  defp reference_for_model(%LLMDB.Model{extra: %{wire: %{protocol: "openai_responses"}}}),
    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder

  defp reference_for_model(%LLMDB.Model{extra: %{wire: %{protocol: "openai_codex_responses"}}}),
    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder

  defp reference_for_model(_model), do: ReqLLM.Provider.Defaults.ResponseBuilder

  defp vertex_claude_model?(%LLMDB.Model{} = model) do
    model_id = model.provider_model_id || model.id || ""
    extra = model.extra || %{}
    extra_family = extra[:family]

    String.starts_with?(model_id, "claude-") or
      (is_binary(extra_family) and String.starts_with?(extra_family, "claude"))
  end
end

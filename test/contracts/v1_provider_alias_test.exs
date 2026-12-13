defmodule ReqLLM.V1ProviderAliasTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.{OpenRouter, XAI}

  @moduletag contract: :public_api

  test "OpenRouter still translates the V1 option names and warns for each" do
    opts = [
      models: ["anthropic/claude"],
      route: "fallback",
      provider: %{order: ["Anthropic"]},
      transforms: ["middle-out"],
      top_k: 8,
      repetition_penalty: 1.2,
      min_p: 0.1,
      top_a: 0.2,
      top_logprobs: 3
    ]

    {translated, warnings} = OpenRouter.translate_options(:chat, %{id: "anthropic/claude"}, opts)

    for {name, value} <- opts do
      target = :"openrouter_#{name}"
      assert Keyword.fetch!(translated, target) == value
      refute Keyword.has_key?(translated, name)
      assert "#{name} is deprecated, use #{target} instead" in warnings
    end
  end

  test "xAI converts the old search option to the web search tool" do
    {opts, warnings} =
      XAI.translate_options(:chat, %{id: "grok-3"}, search_parameters: %{mode: "on"})

    assert opts[:xai_tools] == [%{"type" => "web_search"}]
    refute Keyword.has_key?(opts, :search_parameters)
    assert Enum.any?(warnings, &String.contains?(&1, "search_parameters is deprecated"))
  end

  test "usage keeps both reasoning counters and the V1 precedence rule" do
    for counters <- [
          %{reasoning: 7},
          %{reasoning_tokens: 7},
          %{reasoning: 7, reasoning_tokens: 9}
        ] do
      assert %{reasoning: 7, reasoning_tokens: 7} = ReqLLM.Usage.normalize(counters)
    end
  end
end

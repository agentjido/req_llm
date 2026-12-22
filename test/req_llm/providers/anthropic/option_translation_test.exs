defmodule ReqLLM.Providers.Anthropic.OptionTranslationTest do
  @moduledoc """
  Tests how Anthropic translate_options/3 maps budget thinking onto adaptive
  models and adjusts sampling, token and tool choice options for thinking.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Anthropic

  describe "budget thinking on adaptive models" do
    test "maps budget_tokens to an adaptive effort level" do
      model = ReqLLM.model!("anthropic:claude-opus-4-8")

      for {budget, effort} <- [
            {1_024, "low"},
            {2_048, "medium"},
            {4_096, "high"},
            {8_192, "max"},
            {32_000, "max"}
          ] do
        {opts, _warnings} =
          Anthropic.translate_options(:chat, model,
            thinking: %{type: "enabled", budget_tokens: budget},
            temperature: 0.4
          )

        assert Keyword.get(opts, :thinking) == %{type: "adaptive", display: "summarized"}
        assert Keyword.get(opts, :output_config) == %{effort: effort}
        refute Keyword.has_key?(opts, :temperature)
      end
    end

    test "uses medium effort when the enabled thinking has no budget" do
      model = ReqLLM.model!("anthropic:claude-opus-4-8")

      {opts, []} = Anthropic.translate_options(:chat, model, thinking: %{type: "enabled"})

      assert Keyword.get(opts, :output_config) == %{effort: "medium"}
    end

    test "converts string-keyed enabled thinking to adaptive thinking" do
      model = ReqLLM.model!("anthropic:claude-opus-4-8")

      {opts, [warning]} =
        Anthropic.translate_options(:chat, model,
          thinking: %{"type" => "enabled", "budget_tokens" => 4_096},
          top_k: 5
        )

      assert Keyword.get(opts, :thinking) == %{type: "adaptive", display: "summarized"}
      assert Keyword.get(opts, :output_config) == %{effort: "high"}
      refute Keyword.has_key?(opts, :top_k)
      assert warning =~ "does not accept :top_k"
    end

    test "reads a string budget and gives atom keys precedence for mixed input" do
      model = ReqLLM.model!("anthropic:claude-opus-4-8")
      thinking = %{"type" => "enabled", "budget_tokens" => 1_024}
      {low, []} = Anthropic.translate_options(:chat, model, thinking: thinking)
      assert low[:output_config] == %{effort: "low"}

      {high, []} =
        Anthropic.translate_options(:chat, model,
          thinking: Map.put(thinking, :budget_tokens, 4_096)
        )

      assert high[:output_config] == %{effort: "high"}
    end

    test "keeps an explicit adaptive display" do
      model = ReqLLM.model!("anthropic:claude-opus-4-8")
      thinking = %{"type" => "adaptive", "display" => "omitted"}

      {opts, []} = Anthropic.translate_options(:chat, model, thinking: thinking)

      assert Keyword.get(opts, :thinking) == thinking
    end
  end

  describe "adaptive effort fallbacks" do
    test "lowers xhigh and max to high when the model lists neither" do
      model = adaptive_model_with_effort_values(["low", "medium", "high"])

      for effort <- [:xhigh, :max] do
        {opts, []} = Anthropic.translate_options(:chat, model, reasoning_effort: effort)
        assert Keyword.get(opts, :output_config) == %{effort: "high"}
      end
    end

    test "accepts atom effort values and ignores values of other types" do
      model = adaptive_model_with_effort_values([:low, :xhigh, 3])

      {opts, []} = Anthropic.translate_options(:chat, model, reasoning_effort: :max)

      assert Keyword.get(opts, :output_config) == %{effort: "xhigh"}
    end

    test "treats a non-list values entry as no supported efforts" do
      model = adaptive_model_with_effort_values("xhigh")

      {opts, []} = Anthropic.translate_options(:chat, model, reasoning_effort: :xhigh)

      assert Keyword.get(opts, :output_config) == %{effort: "high"}
    end
  end

  describe "budget thinking adjustments" do
    test "raises max_tokens above the thinking budget" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      {opts, []} =
        Anthropic.translate_options(:chat, model, reasoning_effort: :medium, max_tokens: 2_048)

      assert Keyword.get(opts, :thinking) == %{type: "enabled", budget_tokens: 2_048}
      assert Keyword.get(opts, :max_tokens) == 2_249
    end

    test "keeps max_tokens that already exceed the thinking budget" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      {opts, []} =
        Anthropic.translate_options(:chat, model, reasoning_effort: :medium, max_tokens: 2_049)

      assert Keyword.get(opts, :max_tokens) == 2_049
    end

    test "keeps top_p inside the range extended thinking accepts" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      {opts, []} =
        Anthropic.translate_options(:chat, model, reasoning_effort: :low, top_p: 0.97)

      assert Keyword.get(opts, :top_p) == 0.97
    end

    test "clamps top_p above 1.0 to 1.0" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      {opts, [warning]} =
        Anthropic.translate_options(:chat, model, reasoning_effort: :low, top_p: 1.5)

      assert Keyword.get(opts, :top_p) == 1.0
      assert warning =~ ":top_p was changed from 1.5 to 1.0"
    end

    test "turns a forced any tool choice into auto so thinking stays on" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      {opts, []} =
        Anthropic.translate_options(:chat, model,
          reasoning_effort: :low,
          tool_choice: %{type: "any"}
        )

      assert Keyword.get(opts, :tool_choice) == %{type: "auto"}
      assert Keyword.get(opts, :thinking) == %{type: "enabled", budget_tokens: 1_024}
    end
  end

  defp adaptive_model_with_effort_values(values) do
    model = ReqLLM.model!("anthropic:claude-opus-4-7")
    reasoning = Map.put(model.capabilities.reasoning, :effort, %{supported: true, values: values})
    %{model | capabilities: %{model.capabilities | reasoning: reasoning}, extra: %{}}
  end
end

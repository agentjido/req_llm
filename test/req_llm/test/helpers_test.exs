defmodule ReqLLM.Test.HelpersTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers

  @required_reasoning_model %{
    provider: :openai,
    id: "test-required-reasoning",
    capabilities: %{reasoning: %{enabled: false}},
    extra: %{constraints: %{reasoning_effort: "required"}}
  }

  describe "token_budget_for/1" do
    test "short prompts use a stable allowance independent of model size and cost" do
      assert token_budget_for("openai:gpt-4o-mini") == 1024
      assert token_budget_for("google:gemini-2.0-flash-exp") == 1024
    end

    test "allow room for reasoning and a final answer" do
      assert token_budget_for("google_vertex:gemini-2.5-pro") == 5000
      assert token_budget_for("anthropic:claude-haiku-4-5-20251001") == 5000
      assert token_budget_for(@required_reasoning_model) == 5000
    end

    test "respect a smaller model output limit" do
      model = Map.put(@required_reasoning_model, :limits, %{output: 2048})
      assert token_budget_for(model) == 2048
    end
  end

  describe "reasoning_overlay/3" do
    test "applies token constraints for models with reasoning capability" do
      # This test demonstrates the bug: reasoning_overlay should detect models with
      # reasoning: %{enabled: true} and apply higher token budgets, but currently fails
      # because it pattern matches on reasoning: true instead of reasoning: %{enabled: true}

      model_spec = "google_vertex:gemini-2.5-pro"
      base_opts = [max_tokens: 50, temperature: 0.0]
      min_tokens = 2000

      result = reasoning_overlay(model_spec, base_opts, min_tokens)

      # Should bump max_tokens to at least 4001 (GoogleVertex.thinking_constraints min)
      # or the specified min_tokens, whichever is higher
      assert result[:max_tokens] >= 4001,
             "Expected max_tokens to be at least 4001 for reasoning model, got #{result[:max_tokens]}"

      # Should also apply temperature constraint from thinking_constraints
      assert result[:temperature] == 1.0,
             "Expected temperature to be 1.0 for reasoning model, got #{result[:temperature]}"

      # Should include reasoning_effort
      assert result[:reasoning_effort] == :low,
             "Expected reasoning_effort to be set"
    end

    test "does not modify non-reasoning models" do
      # Non-reasoning models should pass through unchanged
      model_spec = "openai:gpt-4o-mini"
      base_opts = [max_tokens: 50, temperature: 0.5]

      result = reasoning_overlay(model_spec, base_opts)

      assert result == base_opts
    end

    test "applies token constraints for models with required reasoning metadata" do
      base_opts = [max_tokens: 100, temperature: 0.9]

      result = reasoning_overlay(@required_reasoning_model, base_opts, 2000)

      assert result[:max_tokens] == 2000
      assert result[:reasoning_effort] == :low
    end

    test "preserves explicit reasoning effort" do
      base_opts = [max_tokens: 100, reasoning_effort: :medium]

      result = reasoning_overlay(@required_reasoning_model, base_opts, 2000)

      assert result[:max_tokens] == 2000
      assert result[:reasoning_effort] == :medium
    end
  end
end

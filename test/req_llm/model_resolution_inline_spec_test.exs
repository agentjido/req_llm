defmodule ReqLLM.ModelResolutionInlineSpecTest do
  use ExUnit.Case, async: true

  describe "ReqLLM.model/1 inline specs" do
    test "derives the id from :model when only :model is given" do
      assert {:ok, %LLMDB.Model{id: "gpt-4o-mini", model: "gpt-4o-mini", provider: :openai}} =
               ReqLLM.model(%{provider: :openai, model: "gpt-4o-mini"})
    end

    test "fills the legacy :model field of a model struct from its id" do
      assert {:ok, %LLMDB.Model{id: "gpt-4o-mini", model: "gpt-4o-mini"}} =
               ReqLLM.model(%LLMDB.Model{provider: :openai, id: "gpt-4o-mini"})
    end

    test "reports schema errors with their field paths and an example" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_model_spec, reason: reason}} =
               ReqLLM.model(%{provider: :openai, id: "gpt-4o", capabilities: %{chat: "yes"}})

      assert reason ==
               "Invalid inline model spec: capabilities.chat invalid type: expected boolean. " <>
                 ~s(Example: %{provider: :openai, id: "gpt-4o"})
    end

    test "joins several schema errors in one message" do
      pricing = %{currency: "USD", components: [%{kind: "tool", per: 1, rate: 2.0}, %{id: 1}]}

      assert {:error, %ReqLLM.Error.Validation.Error{reason: reason}} =
               ReqLLM.model(%{provider: :openai, id: "gpt-4o", pricing: pricing})

      assert reason =~ "pricing.components.0.id is required, "
      assert reason =~ "pricing.components.1.id invalid type: expected string"
    end
  end

  describe "ReqLLM.model/1 tuple specs" do
    test "returns a provider error for an unknown provider" do
      assert {:error,
              %ReqLLM.Error.Invalid.Provider{provider: :acme_unregistered, message: message}} =
               ReqLLM.model({:acme_unregistered, "model-1", []})

      assert message ==
               "Provider :acme_unregistered is not available. Ensure the provider is properly configured or use an inline model spec."
    end
  end

  describe "Google tiered pricing" do
    test "replaces flat token components with standard and long context tiers" do
      pricing = %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", unit: "token", per: 1_000_000, rate: 9.0},
          %{id: "tool.search", kind: "tool", unit: "call", per: 1000, rate: 1.0}
        ]
      }

      assert {:ok, model} =
               ReqLLM.model(%{provider: :google, id: "gemini-2.5-pro", pricing: pricing})

      ids = Enum.map(model.pricing.components, & &1.id)

      assert "tool.search" in ids
      refute "token.input" in ids
      assert "token.input.standard_context" in ids
      assert "token.input.long_context" in ids
      assert model.cost.input == 1.25
      assert model.cost.output == 10.0
    end
  end
end

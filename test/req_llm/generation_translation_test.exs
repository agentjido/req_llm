defmodule ReqLLM.Generation.TranslationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Generation

  describe "provider translation integration through public API" do
    test "provider with translate_options/3 callback translates options and warns" do
      provider_mod = ReqLLM.Providers.OpenAI
      {:ok, model} = ReqLLM.model("openai:o1-mini")
      opts = [max_tokens: 1000, temperature: 0.7]

      {translated, warnings} = provider_mod.translate_options(:chat, model, opts)

      assert translated[:max_completion_tokens] == 1000
      refute Keyword.has_key?(translated, :max_tokens)
      refute Keyword.has_key?(translated, :temperature)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ ":temperature"))
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
    end
  end

  describe "dynamic_schema/1 includes on_unsupported option" do
    test "on_unsupported option validates correctly" do
      provider_mod = ReqLLM.Providers.OpenAI
      schema = ReqLLM.Provider.Options.compose_schema(Generation.schema(), provider_mod)

      # Valid values
      assert {:ok, validated} = NimbleOptions.validate([on_unsupported: :warn], schema)
      assert validated[:on_unsupported] == :warn

      assert {:ok, validated} = NimbleOptions.validate([on_unsupported: :error], schema)
      assert validated[:on_unsupported] == :error

      assert {:ok, validated} = NimbleOptions.validate([on_unsupported: :ignore], schema)
      assert validated[:on_unsupported] == :ignore

      # Invalid value
      assert {:error, _} = NimbleOptions.validate([on_unsupported: :invalid], schema)

      # Default value
      assert {:ok, validated} = NimbleOptions.validate([], schema)
      assert validated[:on_unsupported] == :warn
    end
  end
end

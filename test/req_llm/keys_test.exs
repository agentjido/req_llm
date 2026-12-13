defmodule ReqLLM.KeysTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  alias ReqLLM.Keys

  setup do
    ReqLLM.Test.Env.isolate!(["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GROQ_API_KEY"])
    ReqLLM.TestSupport.ApplicationConfig.isolate!([:anthropic_api_key])
  end

  describe "config_key/1" do
    test "returns correct application config key format for atoms" do
      assert Keys.config_key(:anthropic) == :anthropic_api_key
      assert Keys.config_key(:openai) == :openai_api_key
      assert Keys.config_key(:google) == :google_api_key
    end
  end

  describe "env_var_name/1" do
    test "catalog keys follow local overrides while explicit provider settings take precedence" do
      %{snapshot: snapshot, opts: opts} = LLMDB.Store.get()
      on_exit(fn -> LLMDB.Store.put!(snapshot, opts) end)

      custom = %{openai: [env: ["LOCAL_API_KEY"]], meta: [env: ["OTHER_API_KEY"]]}
      assert {:ok, _} = LLMDB.load(custom: custom)
      assert Keys.env_var_name(:openai) == "LOCAL_API_KEY"
      assert Keys.env_var_name(:meta) == "MODEL_API_KEY"
      assert Keys.catalog_env_key(:amazon_bedrock) == "AMAZON_BEDROCK_API_KEY"
      assert Keys.catalog_env_key(:unknown_provider) == "UNKNOWN_PROVIDER_API_KEY"
    end

    test "returns correct environment variable name format for atoms" do
      assert Keys.env_var_name(:anthropic) == "ANTHROPIC_API_KEY"
      assert Keys.env_var_name(:openai) == "OPENAI_API_KEY"
      assert Keys.env_var_name(:google) == "GOOGLE_API_KEY"
    end
  end

  describe "get/1 and get/2" do
    test "returns {:ok, key, source} with source information" do
      System.put_env("ANTHROPIC_API_KEY", "test-key")

      assert {:ok, "test-key", :system} = Keys.get(:anthropic, [])
    end

    test "returns {:error, reason} when no key found" do
      assert {:error, reason} = Keys.get(:anthropic, [])
      assert reason =~ "ANTHROPIC_API_KEY"
    end

    test "works with ReqLLM.Model structs" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
      System.put_env("ANTHROPIC_API_KEY", "test-key")

      assert {:ok, "test-key", :system} = Keys.get(model, [])
    end

    test "uses default options with ReqLLM.Model structs" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
      System.put_env("ANTHROPIC_API_KEY", "test-key")

      assert {:ok, "test-key", :system} = Keys.get(model)
    end
  end

  describe "get!/2" do
    test "returns api_key from options (highest priority)" do
      opts = [api_key: "option-key"]
      System.put_env("ANTHROPIC_API_KEY", "env-key")
      Application.put_env(:req_llm, :anthropic_api_key, "app-key")

      assert Keys.get!(:anthropic, opts) == "option-key"
    end

    test "returns key from Application config when no option provided" do
      Application.put_env(:req_llm, :anthropic_api_key, "app-key")
      System.put_env("ANTHROPIC_API_KEY", "env-key")

      assert Keys.get!(:anthropic, []) == "app-key"
    end

    test "returns key from System env when no option or config provided" do
      System.put_env("ANTHROPIC_API_KEY", "env-key")

      assert Keys.get!(:anthropic, []) == "env-key"
    end

    test "raises error when no key found anywhere" do
      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/ANTHROPIC_API_KEY/, fn ->
        Keys.get!(:anthropic, [])
      end
    end

    test "raises error when key is empty string" do
      opts = [api_key: ""]

      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        Keys.get!(:anthropic, opts)
      end
    end

    test "handles different provider names correctly" do
      System.put_env("OPENAI_API_KEY", "openai-key")
      System.put_env("ANTHROPIC_API_KEY", "anthropic-key")

      assert Keys.get!(:openai, []) == "openai-key"
      assert Keys.get!(:anthropic, []) == "anthropic-key"
    end

    test "works with different provider names" do
      System.put_env("GROQ_API_KEY", "groq-key")

      assert Keys.get!(:groq, []) == "groq-key"
    end
  end
end

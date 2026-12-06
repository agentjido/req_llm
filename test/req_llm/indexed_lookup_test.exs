defmodule ReqLLM.IndexedLookupTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  setup do
    original_lookup = Application.get_env(:req_llm, :catalog_lookup)
    original_policy = Application.get_env(:llm_db, :integrity_policy)

    on_exit(fn ->
      restore_env(:req_llm, :catalog_lookup, original_lookup)
      restore_env(:llm_db, :integrity_policy, original_policy)
    end)

    :ok
  end

  test "resolves model.json definitions with explicit provider_model_id through ReqLLM" do
    attrs = %{
      id: "example/new-model",
      provider: :openrouter,
      provider_model_id: "example/new-model-2026-12",
      limits: %{context: 128_000, output: 4_096},
      modalities: %{input: [:text], output: [:text]},
      capabilities: %{chat: true}
    }

    assert {:ok, model} = LLMDB.Model.new(attrs)
    assert {:ok, resolved} = ReqLLM.model(model)
    assert resolved.provider == :openrouter
    assert resolved.provider_model_id == "example/new-model-2026-12"
    assert resolved.limits.context == 128_000

    assert {:ok, request} =
             ReqLLM.Providers.OpenRouter.prepare_request(
               :chat,
               resolved,
               "hello",
               api_key: "test-key"
             )

    encoded = ReqLLM.Providers.OpenRouter.encode_body(request)
    body = ReqLLM.Test.Helpers.json_body(encoded)
    assert body["model"] == "example/new-model-2026-12"
  end

  test "indexed lookup falls back cleanly on current llm_db and handles lookup_catalog_provider" do
    Application.put_env(:req_llm, :catalog_lookup, :indexed)
    Application.put_env(:llm_db, :integrity_policy, :off)

    assert {:ok, %LLMDB.Model{provider: :openai, id: "gpt-4o"}} = ReqLLM.model("openai:gpt-4o")
    assert {:ok, %LLMDB.Provider{id: :openai}} = ReqLLM.lookup_catalog_provider(:openai)

    warning =
      capture_io(:stderr, fn ->
        assert {:ok, %LLMDB.Model{provider: :openai, id: "typo-nonexistent-model"}} =
                 ReqLLM.model("openai:typo-nonexistent-model")
      end)

    assert warning =~ "Using unverified model: openai:typo-nonexistent-model"
  end

  test "effective_base_url uses lookup_catalog_provider without error" do
    Application.put_env(:req_llm, :catalog_lookup, :indexed)
    {:ok, model} = LLMDB.Model.new(%{id: "gpt-4o", provider: :openai})

    base_url = ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, [])
    assert is_binary(base_url)
    assert String.starts_with?(base_url, "https://")
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end

defmodule ReqLLM.IndexedLookupTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  test "catalog fixtures can add an offer after the application preloads the catalog" do
    id = "req-llm-preload-fixture"
    assert {:error, _} = LLMDB.model(:openai, id)

    ReqLLM.Test.CatalogFixture.install!(:req_llm_preload_fixture, [
      %{provider: :openai, id: id, provider_model_id: "wire-id"}
    ])

    assert {:ok, %LLMDB.Model{id: ^id, provider_model_id: "wire-id"}} =
             LLMDB.model(:openai, id)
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

    body = ReqLLM.Test.Helpers.json_body(request)
    assert body["model"] == "example/new-model-2026-12"
  end

  test "reads provider metadata and handles unknown model IDs" do
    assert {:ok, %LLMDB.Model{provider: :openai, id: "gpt-4o"}} = ReqLLM.model("openai:gpt-4o")
    assert {:ok, %LLMDB.Provider{id: :openai}} = LLMDB.provider(:openai)

    warning =
      capture_io(:stderr, fn ->
        assert {:ok, %LLMDB.Model{provider: :openai, id: "typo-nonexistent-model"}} =
                 ReqLLM.model("openai:typo-nonexistent-model")
      end)

    assert warning =~ "Using unverified model: openai:typo-nonexistent-model"
  end

  test "a catalog miss preserves the requested provider and wire ID" do
    capture_io(:stderr, fn ->
      assert {:ok, %LLMDB.Model{provider: :amazon_bedrock, id: "openai:nonexistent-model-xyz"}} =
               ReqLLM.model("openai:nonexistent-model-xyz@amazon.bedrock")

      assert {:ok, %LLMDB.Model{provider: :amazon_bedrock, id: "nonexistent-model-xyz"}} =
               ReqLLM.model("amazon.bedrock:nonexistent-model-xyz")
    end)

    assert {:ok, %LLMDB.Provider{id: :amazon_bedrock}} = LLMDB.provider(:amazon_bedrock)
  end

  test "effective_base_url uses catalog provider lookup without error" do
    {:ok, model} = LLMDB.Model.new(%{id: "gpt-4o", provider: :openai})

    base_url = ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, [])
    assert is_binary(base_url)
    assert String.starts_with?(base_url, "https://")
  end
end

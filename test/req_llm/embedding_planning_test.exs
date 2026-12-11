defmodule ReqLLM.EmbeddingPlanningTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.HTTP.Test, as: HTTPTest

  defmodule HTTP do
  end

  test "embed returns a single vector through the planning input" do
    HTTPTest.stub(HTTP, fn _req ->
      HTTPTest.json(%{
        "data" => [%{"embedding" => [0.1, 0.2], "index" => 0}],
        "usage" => %{"prompt_tokens" => 1, "total_tokens" => 1}
      })
    end)

    assert {:ok, [0.1, 0.2]} =
             ReqLLM.Embedding.embed(
               "openai:text-embedding-3-small",
               "Hello",
               api_key: "test-key",
               http_options: [adapter: {HTTPTest, HTTP}]
             )
  end

  test "embed returns the same error for an unknown model" do
    assert {:error, :unknown_provider} = ReqLLM.Embedding.embed("unsupported:model", "Hello")
    assert {:error, :unknown_provider} = ReqLLM.Embedding.embed("unsupported:model", ["Hello"])
  end

  test "rerank returns the same error for an unknown model" do
    assert {:error, :unknown_provider} =
             ReqLLM.Rerank.rerank("unsupported:model", query: "q", documents: ["a"])
  end
end

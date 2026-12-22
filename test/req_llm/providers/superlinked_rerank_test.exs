defmodule ReqLLM.Providers.SuperlinkedRerankTest do
  use ExUnit.Case, async: true

  defp rerank_model do
    LLMDB.Model.new!(%{
      id: "Qwen/Qwen3-Reranker-0.6B",
      provider: :superlinked,
      capabilities: %{rerank: true}
    })
  end

  defp rerank(stub_name, status, body) do
    Req.Test.stub(stub_name, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)

    ReqLLM.rerank(rerank_model(),
      query: "best city",
      documents: ["Paris", "Berlin"],
      api_key: "test-key",
      max_retries: 0,
      req_http_options: [plug: {Req.Test, stub_name}]
    )
  end

  test "non-2xx score responses become Superlinked API errors" do
    assert {:error, %ReqLLM.Error.API.Request{} = error} =
             rerank(__MODULE__.ErrorHTTP, 422, %{"detail" => "query too long"})

    assert error.reason == "Superlinked API error"
    assert error.status == 422
    assert error.response_body == %{"detail" => "query too long"}
  end

  test "rejects score lists with item IDs that are not document indexes" do
    for scores <- [
          [%{"item_id" => "first", "score" => 0.9}],
          [%{"score" => 0.9}],
          [%{"item_id" => "0", "score" => 0.8}, %{"item_id" => "1x", "score" => 0.7}]
        ] do
      assert {:error, error} =
               rerank(__MODULE__.InvalidIdsHTTP, 200, %{"model" => "m", "scores" => scores})

      assert Exception.message(error) =~ "Invalid rerank response format"
    end
  end

  test "passes Cohere-style results bodies through unchanged" do
    assert {:ok, response} =
             rerank(__MODULE__.ResultsHTTP, 200, %{
               "results" => [%{"index" => 1, "relevance_score" => 0.6}]
             })

    assert response.results == [%{index: 1, relevance_score: 0.6, document: "Berlin"}]
  end
end

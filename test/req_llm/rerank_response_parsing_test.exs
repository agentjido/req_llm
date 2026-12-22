defmodule ReqLLM.RerankResponseParsingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Rerank

  @model %{provider: :cohere, id: "rerank-v3.5"}

  defp stub_json(name, fun) do
    Req.Test.stub(name, fn conn -> Req.Test.json(conn, fun.(conn.body_params)) end)
    [req_http_options: [plug: {Req.Test, name}], max_retries: 0]
  end

  defp rerank(documents, response_fun, extra_opts \\ []) do
    name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"

    Rerank.rerank(
      @model,
      [query: "q", documents: documents] ++ extra_opts ++ stub_json(name, response_fun)
    )
  end

  describe "argument validation" do
    test "rerank/1 rejects the missing query" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               Rerank.rerank(@model)

      assert parameter == "query: expected a non-empty string"
    end

    test "rerank!/1 raises the validation error" do
      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/query: expected a non-empty string/, fn ->
        Rerank.rerank!(@model)
      end
    end

    test "rejects missing documents" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               Rerank.rerank(@model, query: "q")

      assert parameter == "documents: expected a non-empty list of strings"
    end

    test "accepts models that enable rerank through a capability map" do
      model = %LLMDB.Model{
        provider: :cohere,
        id: "custom-ranker",
        model: "custom-ranker",
        capabilities: %{rerank: %{enabled: true}}
      }

      assert {:ok, %LLMDB.Model{id: "custom-ranker"}} = Rerank.validate_model(model)
    end
  end

  describe "batching" do
    test "splits more than 1000 documents into batches of 1000 by default" do
      documents = Enum.map(1..1001, &"Doc #{&1}")

      {:ok, response} =
        rerank(documents, fn body ->
          %{"results" => [%{"index" => 0, "relevance_score" => length(body["documents"])}]}
        end)

      assert response.meta.batch_count == 2

      assert response.results == [
               %{index: 0, relevance_score: 1000.0, document: "Doc 1"},
               %{index: 1000, relevance_score: 1.0, document: "Doc 1001"}
             ]
    end
  end

  describe "response validation" do
    test "rejects a response whose results are not a list" do
      assert {:error, %ReqLLM.Error.API.Response{reason: "Invalid rerank response format"}} =
               rerank(["a"], fn _ -> %{"results" => %{"index" => 0}} end)
    end

    test "rejects results that are not objects" do
      assert {:error, %ReqLLM.Error.API.Response{reason: "Invalid rerank response format"}} =
               rerank(["a"], fn _ -> %{"results" => [0]} end)
    end

    test "rejects results without a numeric relevance score" do
      assert {:error, %ReqLLM.Error.API.Response{response_body: %{"index" => 0}}} =
               rerank(["a"], fn _ -> %{"results" => [%{"index" => 0}]} end)
    end
  end

  describe "meta normalization" do
    test "normalizes known usage keys, keeps unknown string keys and drops non-numbers" do
      {:ok, response} =
        rerank(["a"], fn _ ->
          %{
            "results" => [%{"index" => 0, "relevance_score" => 1}],
            "meta" => %{
              "billed_units" => %{
                "images" => 2,
                "image_tokens" => 3.5,
                "output_tokens" => 4,
                "classifications" => 1,
                "custom_units" => 7,
                "ignored" => "n/a"
              },
              "tokens" => %{"input_tokens" => "unknown"},
              "cached_tokens" => 5,
              "warnings" => [1, "kept"]
            }
          }
        end)

      assert response.meta == %{
               billed_units: %{
                 :images => 2,
                 :image_tokens => 3.5,
                 :output_tokens => 4,
                 :classifications => 1,
                 "custom_units" => 7
               },
               cached_tokens: 5,
               warnings: ["kept"],
               batch_count: 1
             }

      assert response.results == [%{index: 0, relevance_score: 1.0, document: "a"}]
    end

    test "drops meta that is empty after normalization or not an object" do
      {:ok, response} =
        rerank(
          ["a", "b"],
          fn body ->
            meta =
              case body["documents"] do
                ["a"] -> %{"warnings" => [1], "billed_units" => %{}}
                ["b"] -> "not a map"
              end

            %{"results" => [%{"index" => 0, "relevance_score" => 0.5}], "meta" => meta}
          end,
          batch_size: 1
        )

      assert response.meta == %{batch_count: 2}
    end

    test "sums cached tokens across batches" do
      {:ok, response} =
        rerank(
          ["a", "b"],
          fn _ ->
            %{
              "results" => [%{"index" => 0, "relevance_score" => 0.5}],
              "meta" => %{"cached_tokens" => 3}
            }
          end,
          batch_size: 1
        )

      assert response.meta == %{cached_tokens: 6, batch_count: 2}
    end
  end
end

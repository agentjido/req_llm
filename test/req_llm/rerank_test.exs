defmodule ReqLLM.RerankTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  import ReqLLM.Test.Helpers, only: [pricing_from_cost: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Rerank

  describe "validate_model/1" do
    test "accepts catalog rerank models" do
      assert {:ok, %LLMDB.Model{provider: :cohere, id: "rerank-v3.5"} = model} =
               Rerank.validate_model("cohere:rerank-v3.5")

      assert get_in(model.capabilities, [:rerank]) == true
    end

    test "accepts inline rerank models outside the catalog" do
      assert {:ok, %LLMDB.Model{provider: :cohere, id: "rerank-v3.5"}} =
               Rerank.validate_model(%{provider: :cohere, id: "rerank-v3.5"})
    end

    test "accepts inline rerank models declared through capabilities" do
      assert {:ok, %LLMDB.Model{provider: :cohere, id: "custom-rerank"}} =
               Rerank.validate_model(%{
                 provider: :cohere,
                 id: "custom-rerank",
                 capabilities: %{rerank: true}
               })
    end

    test "rejects non-rerank models" do
      assert {:error, error} = Rerank.validate_model("openai:gpt-4o")
      assert Exception.message(error) =~ "does not support reranking operations"
    end
  end

  describe "rerank/2" do
    setup do
      ReqLLM.Test.TelemetryEvents.attach([[:req_llm, :token_usage], [:req_llm, :request, :stop]])

      HTTPTest.stub(__MODULE__.SingleBatch, fn req ->
        body = req.body |> IO.iodata_to_binary() |> Jason.decode!()

        assert Request.build_uri(req).path == "/v2/rerank"
        assert body["model"] == "rerank-v3.5"
        assert body["query"] == "capital of the United States?"
        assert body["documents"] == ["Carson City", "Washington, D.C.", "Saipan"]
        assert body["top_n"] == 2

        HTTPTest.json(%{
          "id" => "rerank-single",
          "results" => [
            %{"index" => 1, "relevance_score" => 0.99},
            %{"index" => 2, "relevance_score" => 0.22}
          ],
          "meta" => %{
            "billed_units" => %{"search_units" => 1},
            "tokens" => %{"input_tokens" => 12},
            "warnings" => ["unit-test"]
          }
        })
      end)

      HTTPTest.stub(__MODULE__.Batching, fn req ->
        body = req.body |> IO.iodata_to_binary() |> Jason.decode!()

        response =
          case body["documents"] do
            ["Doc 1", "Doc 2"] ->
              %{
                "id" => "rerank-batch-1",
                "results" => [
                  %{"index" => 0, "relevance_score" => 0.6},
                  %{"index" => 1, "relevance_score" => 0.4}
                ],
                "meta" => %{"billed_units" => %{"search_units" => 1}}
              }

            ["Doc 3", "Doc 4"] ->
              %{
                "id" => "rerank-batch-2",
                "results" => [
                  %{"index" => 0, "relevance_score" => 0.95},
                  %{"index" => 1, "relevance_score" => 0.85}
                ],
                "meta" => %{
                  "billed_units" => %{"search_units" => 1},
                  "warnings" => ["batch-two"]
                }
              }
          end

        HTTPTest.json(response)
      end)

      :ok
    end

    test "rejects non-keyword opts" do
      assert {:error, error} = Rerank.rerank(%{provider: :cohere, id: "rerank-v3.5"}, %{})
      assert Exception.message(error) =~ "expected a keyword list"
    end

    test "rejects empty queries" do
      assert {:error, error} =
               Rerank.rerank(%{provider: :cohere, id: "rerank-v3.5"},
                 query: "",
                 documents: ["Doc"]
               )

      assert Exception.message(error) =~ "query: expected a non-empty string"
    end

    test "rejects invalid documents" do
      assert {:error, error} =
               Rerank.rerank(
                 %{provider: :cohere, id: "rerank-v3.5"},
                 query: "x",
                 documents: ["Doc", 1]
               )

      assert Exception.message(error) =~ "documents: expected a non-empty list of strings"
    end

    test "returns reranked results with original documents attached" do
      {:ok, response} =
        Rerank.rerank(
          "cohere:rerank-v3.5",
          query: "capital of the United States?",
          documents: ["Carson City", "Washington, D.C.", "Saipan"],
          top_n: 2,
          http_options: [adapter: {HTTPTest, __MODULE__.SingleBatch}]
        )

      assert %ReqLLM.RerankResponse{} = response
      assert response.id == "rerank-single"
      assert response.model == "rerank-v3.5"
      assert response.query == "capital of the United States?"

      assert response.results == [
               %{index: 1, relevance_score: 0.99, document: "Washington, D.C."},
               %{index: 2, relevance_score: 0.22, document: "Saipan"}
             ]

      assert response.meta == %{
               billed_units: %{search_units: 1},
               tokens: %{input_tokens: 12},
               warnings: ["unit-test"],
               batch_count: 1
             }
    end

    test "merges batched rankings into a single global result set" do
      {:ok, response} =
        Rerank.rerank(
          "cohere:rerank-v3.5",
          query: "best docs",
          documents: ["Doc 1", "Doc 2", "Doc 3", "Doc 4"],
          batch_size: 2,
          top_n: 2,
          http_options: [adapter: {HTTPTest, __MODULE__.Batching}]
        )

      assert response.id == "rerank-batch-1, rerank-batch-2"

      assert response.results == [
               %{index: 2, relevance_score: 0.95, document: "Doc 3"},
               %{index: 3, relevance_score: 0.85, document: "Doc 4"}
             ]

      assert response.meta == %{
               billed_units: %{search_units: 2},
               warnings: ["batch-two"],
               batch_count: 2
             }
    end

    test "propagates computed cost fields when pricing metadata is available" do
      model = %{
        provider: :cohere,
        id: "rerank-v3.5",
        pricing: pricing_from_cost(%{input: 2.0, output: 3.0})
      }

      {:ok, response} =
        Rerank.rerank(
          model,
          query: "capital of the United States?",
          documents: ["Carson City", "Washington, D.C.", "Saipan"],
          top_n: 2,
          http_options: [adapter: {HTTPTest, __MODULE__.SingleBatch}]
        )

      assert response.meta == %{
               billed_units: %{search_units: 1},
               tokens: %{input_tokens: 12},
               warnings: ["unit-test"],
               batch_count: 1,
               input_cost: 0.000024,
               output_cost: 0.0,
               reasoning_cost: 0.0,
               total_cost: 0.000024
             }
    end

    test "returns request errors for non-success responses" do
      HTTPTest.stub(__MODULE__.HTTPError, fn _req ->
        HTTPTest.json(500, %{"error" => %{"message" => "server error"}})
      end)

      assert {:error, %ReqLLM.Error.API.Request{status: 500, response_body: body}} =
               Rerank.rerank(
                 %{provider: :cohere, id: "rerank-v3.5"},
                 query: "capital of the United States?",
                 documents: ["Carson City", "Washington, D.C.", "Saipan"],
                 max_retries: 0,
                 http_options: [adapter: {HTTPTest, __MODULE__.HTTPError}]
               )

      assert body == %{"error" => %{"message" => "server error"}}
    end

    test "returns response errors for malformed rerank payloads" do
      HTTPTest.stub(__MODULE__.InvalidPayload, fn _req ->
        HTTPTest.json(%{"results" => [%{"index" => "bad", "relevance_score" => 0.9}]})
      end)

      assert {:error, %ReqLLM.Error.API.Response{reason: "Invalid rerank response format"}} =
               Rerank.rerank(
                 %{provider: :cohere, id: "rerank-v3.5"},
                 query: "capital of the United States?",
                 documents: ["Carson City", "Washington, D.C.", "Saipan"],
                 http_options: [adapter: {HTTPTest, __MODULE__.InvalidPayload}]
               )
    end

    test "returns response errors when rerank indices do not map to documents" do
      HTTPTest.stub(__MODULE__.OutOfRangePayload, fn _req ->
        HTTPTest.json(%{"results" => [%{"index" => 9, "relevance_score" => 0.9}]})
      end)

      assert {:error, %ReqLLM.Error.API.Response{reason: "Invalid rerank response format"}} =
               Rerank.rerank(
                 %{provider: :cohere, id: "rerank-v3.5"},
                 query: "capital of the United States?",
                 documents: ["Carson City", "Washington, D.C.", "Saipan"],
                 http_options: [adapter: {HTTPTest, __MODULE__.OutOfRangePayload}]
               )
    end

    test "rejects invalid batch_size values" do
      assert {:error, error} =
               Rerank.rerank(
                 %{provider: :cohere, id: "rerank-v3.5"},
                 query: "x",
                 documents: ["Doc 1"],
                 batch_size: 0
               )

      assert Exception.message(error) =~ "batch_size"
    end

    test "emits usage telemetry for successful rerank requests" do
      assert {:ok, response} =
               Rerank.rerank(
                 %{provider: :cohere, id: "rerank-v3.5"},
                 query: "capital of the United States?",
                 documents: ["Carson City", "Washington, D.C.", "Saipan"],
                 top_n: 2,
                 http_options: [adapter: {HTTPTest, __MODULE__.SingleBatch}]
               )

      assert response.id == "rerank-single"

      assert_receive {:telemetry_event, [:req_llm, :token_usage], measurements, metadata}
      assert measurements.tokens.input_tokens == 12
      assert measurements.tokens.total_tokens == 12
      assert metadata.operation == :rerank
      assert metadata.provider == :cohere

      assert_receive {:telemetry_event, [:req_llm, :request, :stop], _measurements, stop_meta}
      assert stop_meta.operation == :rerank
      assert stop_meta.usage.tokens.input_tokens == 12
      assert stop_meta.usage.tokens.total_tokens == 12
    end
  end

  describe "rerank!/2" do
    test "returns responses on success" do
      HTTPTest.stub(__MODULE__.BangSingleBatch, fn _req ->
        HTTPTest.json(%{
          "id" => "rerank-single",
          "results" => [%{"index" => 0, "relevance_score" => 0.99}]
        })
      end)

      response =
        Rerank.rerank!(
          %{provider: :cohere, id: "rerank-v3.5"},
          query: "capital",
          documents: ["Washington, D.C."],
          http_options: [adapter: {HTTPTest, __MODULE__.BangSingleBatch}]
        )

      assert response.results == [
               %{index: 0, relevance_score: 0.99, document: "Washington, D.C."}
             ]
    end

    test "raises on errors" do
      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        Rerank.rerank!(%{provider: :cohere, id: "rerank-v3.5"}, query: "", documents: ["Doc"])
      end
    end
  end

  test "numeric metadata keeps new unit names and discards unusable counters" do
    units = %{
      "images" => 2,
      "image_tokens" => 5,
      "classifications" => 1,
      "new_units" => 0.5,
      "ignored" => "unknown"
    }

    meta = %{
      "billed_units" => units,
      "tokens" => %{"output_tokens" => 2},
      "warnings" => [nil],
      "cached_tokens" => 3
    }

    HTTPTest.stub(__MODULE__.Units, fn _ ->
      HTTPTest.json(%{
        "id" => "rank",
        "results" => [%{"index" => 0, "relevance_score" => 1.0}],
        "meta" => meta
      })
    end)

    response =
      ReqLLM.rerank!("cohere:rerank-v3.5",
        query: "q",
        documents: ["one"],
        api_key: "demo",
        http_options: [adapter: {HTTPTest, __MODULE__.Units}]
      )

    assert response.meta.billed_units == %{
             "new_units" => 0.5,
             images: 2,
             image_tokens: 5,
             classifications: 1
           }

    assert response.meta.tokens.output_tokens == 2
    assert response.meta.cached_tokens == 3
    refute Map.has_key?(response.meta, :warnings)
  end
end

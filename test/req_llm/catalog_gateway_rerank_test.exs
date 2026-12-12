defmodule ReqLLM.CatalogGatewayRerankTest do
  use ExUnit.Case, async: false

  alias LLMDB.Model
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Providers.CatalogGateway

  @moduletag contract: :public_api

  setup_all do
    model = %Model{
      provider: :albert,
      id: "bge-reranker-v2-m3",
      model: "bge-reranker-v2-m3",
      provider_model_id: "openweight-rerank",
      capabilities: %{chat: false, rerank: true},
      execution: %{
        rerank: %{
          supported: true,
          family: "cohere_rerank_compatible",
          wire_protocol: "cohere_rerank",
          base_url: "https://api.albert.etalab.gouv.fr",
          path: "/v1/rerank"
        }
      },
      catalog_only: false
    }

    %{model: model}
  end

  setup do
    ReqLLM.Test.Env.isolate!(["ALBERT_API_KEY"])
    System.put_env("ALBERT_API_KEY", "albert-test-key")
    :ok
  end

  test "uses Albert identity, credentials, route, and Cohere-compatible body", %{model: model} do
    HTTPTest.stub(__MODULE__.Albert, fn req ->
      uri = Request.build_uri(req)
      assert uri.host == "api.albert.etalab.gouv.fr"
      assert uri.path == "/v1/rerank"
      assert Request.get_header(req, "authorization") == "Bearer albert-test-key"

      assert Jason.decode!(IO.iodata_to_binary(req.body)) == %{
               "model" => "openweight-rerank",
               "query" => "passport renewal",
               "documents" => ["Renew at city hall", "Submit a tax return online"],
               "top_n" => 1
             }

      HTTPTest.json(%{
        "id" => "albert-rerank",
        "results" => [%{"index" => 0, "relevance_score" => 0.98}]
      })
    end)

    assert {:ok, response} =
             ReqLLM.rerank(model,
               query: "passport renewal",
               documents: ["Renew at city hall", "Submit a tax return online"],
               top_n: 1,
               http_options: [adapter: {HTTPTest, __MODULE__.Albert}]
             )

    assert response.id == "albert-rerank"
    assert response.model == "openweight-rerank"

    assert response.results == [
             %{index: 0, relevance_score: 0.98, document: "Renew at city hall"}
           ]
  end

  test "explicit base URL and path override execution metadata", %{model: model} do
    HTTPTest.stub(__MODULE__.Override, fn req ->
      uri = Request.build_uri(req)
      assert uri.host == "local.example"
      assert uri.path == "/api/custom/rerank"
      HTTPTest.json(%{"results" => []})
    end)

    assert {:ok, response} =
             ReqLLM.rerank(model,
               query: "rank",
               documents: ["one"],
               base_url: "https://local.example/api",
               rerank_path: "/custom/rerank",
               http_options: [adapter: {HTTPTest, __MODULE__.Override}]
             )

    assert response.results == []
  end

  test "rejects missing rerank execution metadata before a request", %{model: model} do
    model = %{model | execution: %{}}

    assert {:error, error} =
             ReqLLM.rerank(model, query: "rank", documents: ["one"])

    assert Exception.message(error) =~ "supported rerank execution contract"
    assert Exception.message(error) =~ "cohere_rerank_compatible"
  end

  test "rejects unsupported rerank execution protocols", %{model: model} do
    model =
      put_in(model.execution.rerank, %{
        supported: true,
        family: "other_rerank",
        wire_protocol: "other_rerank",
        path: "/v1/rerank"
      })

    assert {:error, error} =
             ReqLLM.rerank(model, query: "rank", documents: ["one"])

    assert Exception.message(error) =~ "cohere_rerank_compatible"
    assert Exception.message(error) =~ "cohere_rerank"
  end

  test "selects the catalog gateway from rerank metadata", %{model: model} do
    assert ReqLLM.Provider.Adapter.resolve(model, :rerank) == {:ok, CatalogGateway}
  end

  test "converts Cohere-compatible API failures into exceptions" do
    request = Request.new(private: %{operation: :rerank})
    response = HTTPResponse.new(status: 401, body: %{"message" => "invalid api key"})

    assert {:error, %ReqLLM.Error.API.Response{} = error} =
             CatalogGateway.decode_response(request, response)

    assert error.status == 401
  end
end

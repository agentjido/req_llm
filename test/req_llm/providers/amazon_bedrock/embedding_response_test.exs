defmodule ReqLLM.Providers.AmazonBedrock.EmbeddingResponseTest do
  @moduledoc """
  Tests decoding of Bedrock Cohere embedding responses, the input token count
  header, and embedding error responses through `ReqLLM.embed/3`.
  """

  use ExUnit.Case, async: true

  @model "amazon-bedrock:cohere.embed-english-v3"
  @opts [
    access_key_id: "AKIDEXAMPLE",
    secret_access_key: "example-secret",
    region: "us-east-1",
    req_http_options: [plug: {Req.Test, __MODULE__}]
  ]

  test "returns float embeddings in input order and usage from the token count header" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/model/cohere.embed-english-v3/invoke"
      assert {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body)["texts"] == ["first", "second"]

      conn
      |> Plug.Conn.put_resp_header("x-amzn-bedrock-input-token-count", "7")
      |> Req.Test.json(%{
        "id" => "emb-1",
        "embeddings" => %{"float" => [[0.1, 0.2], [0.3, 0.4]]},
        "texts" => ["first", "second"],
        "response_type" => "embeddings_by_type"
      })
    end)

    assert {:ok, %{embedding: [[0.1, 0.2], [0.3, 0.4]], usage: usage}} =
             ReqLLM.embed(@model, ["first", "second"], @opts ++ [return_usage: true])

    assert usage.input_tokens == 7
  end

  test "accepts a plain list of embeddings without a token count header" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"id" => "emb-2", "embeddings" => [[1.0, -1.0]], "texts" => ["x"]})
    end)

    assert {:ok, [1.0, -1.0]} = ReqLLM.embed(@model, "x", @opts)
  end

  test "ignores a token count header that is not a number" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("x-amzn-bedrock-input-token-count", "many")
      |> Req.Test.json(%{"id" => "emb-3", "embeddings" => [[0.5]], "texts" => ["x"]})
    end)

    assert {:ok, %{embedding: [0.5], usage: usage}} =
             ReqLLM.embed(@model, "x", @opts ++ [return_usage: true])

    assert usage == nil
  end

  test "reports a response that has no float embeddings" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "id" => "emb-4",
        "embeddings" => %{"int8" => [[1, 2]]},
        "texts" => ["x"]
      })
    end)

    assert {:error, %ReqLLM.Error.API.Request{cause: cause}} = ReqLLM.embed(@model, "x", @opts)

    assert %ReqLLM.Error.API.Response{
             reason: "No float embeddings found in response",
             response_body: %{"int8" => [[1, 2]]}
           } = cause
  end

  test "returns the Bedrock error for a rejected embedding request" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{"message" => "Malformed input request"})
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 400, cause: cause} = error} =
             ReqLLM.embed(@model, "x", @opts)

    assert error.reason =~ "Bedrock embedding API error: Malformed input request"

    assert %ReqLLM.Error.API.Response{
             status: 400,
             reason: "Bedrock embedding API error",
             response_body: %{"message" => "Malformed input request"}
           } = cause
  end
end

defmodule ReqLLM.Providers.TelnyxTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Telnyx, async: false

  alias ReqLLM.Providers.Telnyx

  defp telnyx_model(id \\ "zai-org/GLM-5.3-Flash") do
    %LLMDB.Model{
      id: id,
      model: id,
      provider_model_id: id,
      provider: :telnyx,
      capabilities: %{chat: true, tools: %{enabled: true}}
    }
  end

  defp embedding_model do
    ReqLLM.model!(%{
      provider: :telnyx,
      id: "thenlper/gte-large",
      capabilities: %{embeddings: true}
    })
  end

  defp add_tool do
    ReqLLM.tool(
      name: "add",
      description: "Add two integers",
      parameter_schema: [a: [type: :integer, required: true]],
      callback: fn _args -> {:ok, "done"} end
    )
  end

  test "sends chat requests to the Telnyx API with max_tokens and a bearer key" do
    assert {:ok, request} =
             Telnyx.prepare_request(:chat, telnyx_model(), "Hello", max_tokens: 64)

    assert request.options[:base_url] == "https://api.telnyx.com/v2/ai/openai"
    assert request.url.path == "/chat/completions"
    assert Req.Request.get_header(request, "authorization") == ["Bearer test-key-12345"]

    body = request |> Telnyx.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "zai-org/GLM-5.3-Flash"
    assert body["max_tokens"] == 64
    refute Map.has_key?(body, "max_completion_tokens")
  end

  test "sends streaming requests to the Telnyx API with a bearer key" do
    assert {:ok, stream} =
             Telnyx.attach_stream(
               telnyx_model(),
               context_fixture(),
               [api_key: "test-key"],
               :finch
             )

    assert stream.host == "api.telnyx.com"
    assert stream.path == "/v2/ai/openai/chat/completions"
    assert {"Authorization", "Bearer test-key"} in stream.headers
  end

  test "sends a named tool choice in the Chat Completions function shape" do
    opts = [tools: [add_tool()], tool_choice: %{type: "tool", name: "add"}]
    expected = %{"type" => "function", "function" => %{"name" => "add"}}

    assert {:ok, request} = Telnyx.prepare_request(:chat, telnyx_model(), "Add", opts)
    body = request |> Telnyx.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"] == expected

    assert {:ok, stream} =
             Telnyx.attach_stream(
               telnyx_model(),
               context_fixture(),
               [api_key: "test-key"] ++ opts,
               :finch
             )

    assert Jason.decode!(stream.body)["tool_choice"] == expected
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             Telnyx.prepare_request(
               :object,
               telnyx_model(),
               "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]

    body = request |> Telnyx.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"]["function"]["name"] == "structured_output"
  end

  test "sends embedding requests to the Telnyx embeddings path" do
    assert {:ok, request} =
             Telnyx.prepare_request(:embedding, embedding_model(), "Hello", [])

    assert request.options[:base_url] == "https://api.telnyx.com/v2/ai/openai"
    assert request.url.path == "/embeddings"

    body = request |> Telnyx.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "thenlper/gte-large"
    assert body["input"] == "Hello"
  end

  test "keeps the Telnyx error body on an API error" do
    body = %{
      "errors" => [
        %{
          "code" => "10005",
          "title" => "Resource not found",
          "detail" => "model nope/nope could not be found."
        }
      ]
    }

    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(404, Jason.encode!(body))
    end

    assert {:error, %ReqLLM.Error.API.Request{status: 404, response_body: ^body}} =
             ReqLLM.generate_text(telnyx_model(), "Hello", req_http_options: [plug: plug])
  end

  test "rejects every unsupported operation with an accurate error" do
    for operation <- [
          :image,
          :speech,
          :transcription,
          :rerank,
          :ocr,
          :video,
          :compact,
          :evaluate,
          :unsupported
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               Telnyx.prepare_request(
                 operation,
                 telnyx_model(),
                 context_fixture(),
                 []
               )

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object, :embedding]"
    end
  end
end

defmodule ReqLLM.Providers.AtmoRouterTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.AtmoRouter, async: false

  alias ReqLLM.Providers.AtmoRouter

  @model_id "zai/glm-5.4"
  @model_spec "atmorouter:#{@model_id}"

  test "resolves an unlisted model with its route prefix and a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok,
                %LLMDB.Model{
                  provider: :atmorouter,
                  id: "ds/deepseek-flash",
                  model: "ds/deepseek-flash",
                  provider_model_id: "ds/deepseek-flash"
                }} = ReqLLM.model("atmorouter:ds/deepseek-flash")
      end)

    assert warning =~ "Using unverified model: atmorouter:ds/deepseek-flash"
  end

  test "sends chat requests with the full model ID, max_tokens, and a bearer key" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.host == "atmorouter.dev"
      assert conn.request_path == "/v1/chat/completions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key-12345"]
      assert {:ok, encoded, conn} = Plug.Conn.read_body(conn)

      body = Jason.decode!(encoded)
      assert body["model"] == @model_id
      assert body["max_tokens"] == 64
      refute Map.has_key?(body, "max_completion_tokens")

      Req.Test.json(conn, openai_format_json_fixture(model: @model_id, content: "Hi!"))
    end)

    assert {:ok, response} =
             ReqLLM.generate_text(@model_spec, "Hello",
               max_tokens: 64,
               req_http_options: [plug: {Req.Test, __MODULE__}]
             )

    assert ReqLLM.Response.text(response) == "Hi!"
  end

  test "builds a streaming request with the full model ID and a bearer key" do
    assert {:ok, stream} =
             AtmoRouter.attach_stream(
               model_fixture(@model_spec),
               context_fixture(),
               [api_key: "test-key"],
               :finch
             )

    assert stream.host == "atmorouter.dev"
    assert stream.path == "/v1/chat/completions"
    assert {"Authorization", "Bearer test-key"} in stream.headers
    assert %{"model" => @model_id, "stream" => true} = Jason.decode!(stream.body)
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             AtmoRouter.prepare_request(:object, @model_spec, "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert request.options[:operation] == :object
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]

    body = request |> AtmoRouter.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"]["function"]["name"] == "structured_output"
  end

  test "rejects every unsupported operation with an accurate error" do
    for operation <- [
          :embedding,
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
               AtmoRouter.prepare_request(operation, @model_spec, context_fixture(), [])

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object]"
    end
  end
end

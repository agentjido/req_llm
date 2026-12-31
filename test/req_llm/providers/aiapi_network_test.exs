defmodule ReqLLM.Providers.AIAPINetworkTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.AIAPINetwork, async: false

  alias ReqLLM.Providers.AIAPINetwork

  @model_id "deepseek-v4.1-flash"
  @model_spec "aiapi_network:#{@model_id}"

  test "resolves an unlisted model with a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok,
                %LLMDB.Model{
                  provider: :aiapi_network,
                  id: "glm-5.3-flash",
                  model: "glm-5.3-flash",
                  provider_model_id: "glm-5.3-flash"
                }} = ReqLLM.model("aiapi_network:glm-5.3-flash")
      end)

    assert warning =~ "Using unverified model: aiapi_network:glm-5.3-flash"
  end

  test "sends chat requests with the full model ID, max_tokens, and a bearer key" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.host == "api.aiapi.network"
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
             AIAPINetwork.attach_stream(
               model_fixture(@model_spec),
               context_fixture(),
               [api_key: "test-key"],
               :finch
             )

    assert stream.host == "api.aiapi.network"
    assert stream.path == "/v1/chat/completions"
    assert {"Authorization", "Bearer test-key"} in stream.headers
    assert %{"model" => @model_id, "stream" => true} = Jason.decode!(stream.body)
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             AIAPINetwork.prepare_request(:object, @model_spec, "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert request.options[:operation] == :object
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]

    body = request |> AIAPINetwork.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"]["function"]["name"] == "structured_output"
  end

  test "sends a named tool choice in the Chat Completions function shape" do
    tool =
      ReqLLM.Tool.new!(
        name: "add",
        description: "Add two integers",
        parameter_schema: [
          a: [type: :integer, required: true],
          b: [type: :integer, required: true]
        ],
        callback: fn %{a: a, b: b} -> {:ok, a + b} end
      )

    opts = [tools: [tool], tool_choice: %{type: "tool", name: "add"}]
    expected = %{"type" => "function", "function" => %{"name" => "add"}}

    assert {:ok, request} = AIAPINetwork.prepare_request(:chat, @model_spec, "Add", opts)
    body = request |> AIAPINetwork.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"] == expected

    assert {:ok, stream} =
             AIAPINetwork.attach_stream(
               model_fixture(@model_spec),
               context_fixture(),
               [api_key: "test-key"] ++ opts,
               :finch
             )

    assert Jason.decode!(stream.body)["tool_choice"] == expected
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
               AIAPINetwork.prepare_request(operation, @model_spec, context_fixture(), [])

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object]"
    end
  end
end

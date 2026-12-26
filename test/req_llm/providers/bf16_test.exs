defmodule ReqLLM.Providers.BF16Test do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.BF16, async: false

  alias ReqLLM.Providers.BF16

  defp bf16_model(id \\ "deepseek/deepseek-v4.1-flash-uncensored") do
    %LLMDB.Model{
      id: id,
      model: id,
      provider_model_id: id,
      provider: :bf16,
      capabilities: %{chat: true, tools: %{enabled: true}}
    }
  end

  test "resolves an unlisted concrete model string with a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("bf16:deepseek/deepseek-v4.1-flash-uncensored")
        assert model.provider == :bf16
        assert model.id == "deepseek/deepseek-v4.1-flash-uncensored"
        assert model.model == "deepseek/deepseek-v4.1-flash-uncensored"
      end)

    assert warning =~ "Using unverified model: bf16:deepseek/deepseek-v4.1-flash-uncensored"
  end

  test "resolves smart-router model strings including colon-suffixed aliases" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, balanced} = ReqLLM.model("bf16:bf16/auto")
        assert balanced.provider == :bf16
        assert balanced.id == "bf16/auto"

        assert {:ok, fast} = ReqLLM.model("bf16:bf16/auto:fast")
        assert fast.provider == :bf16
        assert fast.id == "bf16/auto:fast"
      end)

    assert warning =~ "Using unverified model: bf16:bf16/auto"
    assert warning =~ "Using unverified model: bf16:bf16/auto:fast"
  end

  test "sends chat requests to the bf16.ai API with max_tokens" do
    assert {:ok, request} =
             BF16.prepare_request(:chat, bf16_model(), "Hello", max_tokens: 64)

    assert request.options[:base_url] == "https://api.bf16.ai/v1"
    assert request.url.path == "/chat/completions"

    body = request |> BF16.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "deepseek/deepseek-v4.1-flash-uncensored"
    assert body["max_tokens"] == 64
    refute Map.has_key?(body, "max_completion_tokens")
  end

  test "sends chat and streaming requests with a bearer key" do
    assert {:ok, request} = BF16.prepare_request(:chat, bf16_model(), "Hello", [])
    assert request.options[:base_url] == "https://api.bf16.ai/v1"
    assert Req.Request.get_header(request, "authorization") == ["Bearer test-key-12345"]

    assert {:ok, stream} =
             BF16.attach_stream(
               bf16_model(),
               context_fixture(),
               [api_key: "test-key"],
               :finch
             )

    assert stream.host == "api.bf16.ai"
    assert stream.path == "/v1/chat/completions"
    assert {"Authorization", "Bearer test-key"} in stream.headers
  end

  test "returns a late provider error after the server has sent HTTP 200" do
    body = %{"error" => %{"message" => "model unavailable", "type" => "server_error"}}

    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, "  " <> Jason.encode!(body))
    end

    assert {:error, %ReqLLM.Error.API.Request{status: 200, response_body: ^body} = error} =
             ReqLLM.generate_text(bf16_model(), "Hello", req_http_options: [plug: plug])

    assert error.reason =~ "model unavailable"
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             BF16.prepare_request(
               :object,
               bf16_model(),
               "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert request.options[:operation] == :object
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]

    body = request |> BF16.encode_body() |> ReqLLM.Test.Helpers.json_body()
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
               BF16.prepare_request(
                 operation,
                 bf16_model(),
                 context_fixture(),
                 []
               )

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object]"
    end
  end
end

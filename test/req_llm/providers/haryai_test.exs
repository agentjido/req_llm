defmodule ReqLLM.Providers.HaryAITest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.HaryAI, async: false

  alias ReqLLM.Providers.HaryAI

  defp haryai_model(id \\ "deepseek-flash") do
    %LLMDB.Model{
      id: id,
      model: id,
      provider_model_id: id,
      provider: :haryai,
      capabilities: %{chat: true, tools: %{enabled: true}}
    }
  end

  test "resolves an unlisted concrete model string with a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("haryai:deepseek-flash")
        assert model.provider == :haryai
        assert model.id == "deepseek-flash"
        assert model.model == "deepseek-flash"
      end)

    assert warning =~ "Using unverified model: haryai:deepseek-flash"
  end

  test "sends chat requests to the HaryAI API with max_tokens" do
    assert {:ok, request} =
             HaryAI.prepare_request(:chat, haryai_model(), "Hello", max_tokens: 64)

    assert request.options[:base_url] == "https://api.haryai.com/v1"
    assert request.url.path == "/chat/completions"

    body = request |> HaryAI.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "deepseek-flash"
    assert body["max_tokens"] == 64
    refute Map.has_key?(body, "max_completion_tokens")
  end

  test "sends chat and streaming requests with a bearer key" do
    assert {:ok, request} = HaryAI.prepare_request(:chat, haryai_model(), "Hello", [])
    assert request.options[:base_url] == "https://api.haryai.com/v1"
    assert Req.Request.get_header(request, "authorization") == ["Bearer test-key-12345"]

    assert {:ok, stream} =
             HaryAI.attach_stream(
               haryai_model(),
               context_fixture(),
               [api_key: "test-key"],
               :finch
             )

    assert stream.host == "api.haryai.com"
    assert stream.path == "/v1/chat/completions"
    assert {"Authorization", "Bearer test-key"} in stream.headers
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             HaryAI.prepare_request(
               :object,
               haryai_model(),
               "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert request.options[:operation] == :object
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]

    body = request |> HaryAI.encode_body() |> ReqLLM.Test.Helpers.json_body()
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
               HaryAI.prepare_request(
                 operation,
                 haryai_model(),
                 context_fixture(),
                 []
               )

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object]"
    end
  end
end

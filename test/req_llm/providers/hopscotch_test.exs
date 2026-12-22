defmodule ReqLLM.Providers.HopscotchTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Hopscotch, async: true

  alias ReqLLM.Providers.Hopscotch

  defp hopscotch_model(id \\ "z-ai/glm-5.3", capabilities \\ %{chat: true}) do
    %LLMDB.Model{
      id: id,
      model: id,
      provider_model_id: id,
      provider: :hopscotch,
      capabilities: Map.merge(%{tools: %{enabled: true}}, capabilities)
    }
  end

  test "resolves pinned model strings without LLMDB catalog support" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("hopscotch:google-aistudio/gemini-4-neon")
        assert model.provider == :hopscotch
        assert model.id == "google-aistudio/gemini-4-neon"
        assert model.model == "google-aistudio/gemini-4-neon"
      end)

    assert warning =~ "Using unverified model: hopscotch:google-aistudio/gemini-4-neon"
  end

  test "sends chat requests to the Hopscotch API with max_tokens" do
    assert {:ok, request} =
             Hopscotch.prepare_request(:chat, hopscotch_model(), "Hello", max_tokens: 64)

    assert request.options[:base_url] == "https://api.hopscotchlabs.ai/v1"
    assert request.url.path == "/chat/completions"

    body = request |> Hopscotch.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "z-ai/glm-5.3"
    assert body["max_tokens"] == 64
    refute Map.has_key?(body, "max_completion_tokens")
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             Hopscotch.prepare_request(
               :object,
               hopscotch_model(),
               "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert request.options[:operation] == :object
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]
  end

  test "prepares embedding requests" do
    model = hopscotch_model("cohere/embed-english-v3.0", %{chat: false, embeddings: true})

    assert {:ok, request} = Hopscotch.prepare_request(:embedding, model, ["one", "two"], [])

    assert request.url.path == "/embeddings"

    body = request |> Hopscotch.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "cohere/embed-english-v3.0"
    assert body["input"] == ["one", "two"]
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
               Hopscotch.prepare_request(
                 operation,
                 hopscotch_model(),
                 context_fixture(),
                 []
               )

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object, :embedding]"
    end
  end
end

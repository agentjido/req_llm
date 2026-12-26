defmodule ReqLLM.Providers.TrustedRouterTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.TrustedRouter, async: false

  alias ReqLLM.Providers.TrustedRouter

  defp trustedrouter_model do
    %LLMDB.Model{
      id: "deepseek/deepseek-v4-flash",
      model: "deepseek/deepseek-v4-flash",
      provider_model_id: "deepseek/deepseek-v4-flash",
      provider: :trustedrouter,
      capabilities: %{chat: true, tools: %{enabled: true}}
    }
  end

  test "resolves a model string that is not in the catalog" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("trustedrouter:example/uncatalogued-model")
        assert model.provider == :trustedrouter
        assert model.id == "example/uncatalogued-model"
        assert model.model == "example/uncatalogued-model"
      end)

    assert warning =~ "Using unverified model: trustedrouter:example/uncatalogued-model"
  end

  test "sends chat requests to the TrustedRouter API with max_tokens" do
    assert {:ok, request} =
             TrustedRouter.prepare_request(:chat, trustedrouter_model(), "Hello", max_tokens: 64)

    assert request.options[:base_url] == "https://api.trustedrouter.com/v1"
    assert request.url.path == "/chat/completions"

    body = request |> TrustedRouter.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["model"] == "deepseek/deepseek-v4-flash"
    assert body["max_tokens"] == 64
    refute Map.has_key?(body, "max_completion_tokens")
  end

  test "sends chat and streaming requests with a bearer key and no app title" do
    assert {:ok, request} =
             TrustedRouter.prepare_request(:chat, trustedrouter_model(), "Hello", [])

    assert Req.Request.get_header(request, "x-title") == []

    assert {:ok, stream} =
             TrustedRouter.attach_stream(
               trustedrouter_model(),
               context_fixture(),
               [api_key: "test-key"],
               :finch
             )

    refute Enum.any?(stream.headers, fn {name, _value} -> String.downcase(name) == "x-title" end)
    assert {"Authorization", "Bearer test-key"} in stream.headers
  end

  test "prepares object requests with a structured-output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

    assert {:ok, request} =
             TrustedRouter.prepare_request(
               :object,
               trustedrouter_model(),
               "Return an answer",
               compiled_schema: schema
             )

    assert request.url.path == "/chat/completions"
    assert request.options[:operation] == :object
    assert [%ReqLLM.Tool{name: "structured_output"}] = request.options[:tools]
  end

  test "sends the privacy requirement on chat and streaming requests" do
    opts = [api_key: "test-key", provider_options: [provider: %{min_privacy: "confidential"}]]
    model = trustedrouter_model()
    assert {:ok, request} = TrustedRouter.prepare_request(:chat, model, "Hello", opts)
    assert {:ok, stream} = TrustedRouter.attach_stream(model, context_fixture(), opts, :finch)

    for body <- [
          ReqLLM.Test.Helpers.json_body(TrustedRouter.encode_body(request)),
          Jason.decode!(stream.body)
        ] do
      assert body["provider"] == %{"min_privacy" => "confidential"}
    end
  end

  test "encodes a batch of embedding inputs" do
    assert {:ok, request} =
             TrustedRouter.prepare_request(:embedding, trustedrouter_model(), ["a", "b"], [])

    assert request.url.path == "/embeddings"
    assert TrustedRouter.build_body(request).input == ["a", "b"]
  end

  test "builds speech and multipart transcription requests" do
    assert {:ok, speech} =
             TrustedRouter.prepare_request(:speech, trustedrouter_model(), "Hello", voice: "eve")

    assert speech.url.path == "/audio/speech"

    assert %{"voice" => "eve", "input" => "Hello", "response_format" => "mp3"} =
             Jason.decode!(speech.body)

    assert {:ok, transcription} =
             TrustedRouter.prepare_request(:transcription, trustedrouter_model(), "audio",
               media_type: "audio/wav",
               provider_options: [provider: %{min_privacy: "confidential"}]
             )

    assert transcription.url.path == "/audio/transcriptions"

    fields = transcription.options.form_multipart
    assert fields[:response_format] == "json"
    assert Jason.decode!(fields[:provider]) == %{"min_privacy" => "confidential"}

    assert {"audio", [filename: "audio.wav", content_type: "audio/wav"]} =
             transcription.options.form_multipart[:file]
  end

  test "reranks documents and retains the result indices and usage" do
    input = %{query: "capital", documents: ["Paris", "France"]}
    opts = [top_n: 1, provider_options: [return_documents: false]]

    assert {:ok, request} =
             TrustedRouter.prepare_request(:rerank, trustedrouter_model(), input, opts)

    assert request.url.path == "/rerank"

    assert TrustedRouter.build_body(request) ==
             Map.merge(input, %{
               model: trustedrouter_model().id,
               top_n: 1,
               return_documents: false
             })

    body = %{
      "results" => [%{"index" => 0, "relevance_score" => 0.9}],
      "usage" => %{"total_tokens" => 8}
    }

    assert {_, %{body: ^body}} =
             TrustedRouter.decode_response(
               {request, Req.Response.new(status: 200, body: Jason.encode!(body))}
             )
  end

  test "returns the original document when the gateway only sends scores" do
    model = %{provider: :trustedrouter, id: "voyage/rerank-2.5", capabilities: %{rerank: true}}

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/rerank"
      assert conn.body_params["return_documents"] == false
      assert conn.body_params["model"] == model.id
      Req.Test.json(conn, %{"results" => [%{"index" => 1, "relevance_score" => 0.9}]})
    end)

    assert {:ok, response} =
             ReqLLM.rerank(model,
               query: "capital",
               documents: ["France", "Paris"],
               top_n: 1,
               provider_options: [return_documents: false],
               req_http_options: [plug: {Req.Test, __MODULE__}]
             )

    assert [%{index: 1, document: "Paris"}] = response.results
  end

  test "rejects every unsupported operation with an accurate error" do
    for operation <- [
          :image,
          :ocr,
          :video,
          :compact,
          :evaluate,
          :unsupported
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               TrustedRouter.prepare_request(
                 operation,
                 trustedrouter_model(),
                 context_fixture(),
                 []
               )

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"

      assert error.parameter =~
               "Supported operations: [:chat, :object, :embedding, :speech, :transcription, :rerank]"
    end
  end
end

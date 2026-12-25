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
               TrustedRouter.prepare_request(
                 operation,
                 trustedrouter_model(),
                 context_fixture(),
                 []
               )

      assert error.parameter =~ "operation: #{inspect(operation)} not supported"
      assert error.parameter =~ "Supported operations: [:chat, :object]"
    end
  end
end

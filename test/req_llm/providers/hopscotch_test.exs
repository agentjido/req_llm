defmodule ReqLLM.Providers.HopscotchTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Hopscotch, async: false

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

  test "resolves a listed model without a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("hopscotch:z-ai/glm-5.3")
        assert model.limits.context == 1_000_000
      end)

    refute warning =~ "Using unverified model"
  end

  test "resolves an unlisted pinned model with a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, model} = ReqLLM.model("hopscotch:example/uncatalogued-model")
        assert model.provider == :hopscotch
        assert model.id == "example/uncatalogued-model"
        assert model.model == model.id
      end)

    assert warning =~ "Using unverified model: hopscotch:example/uncatalogued-model"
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
    body = request |> Hopscotch.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"] == "required"
  end

  test "other models keep the named structured output tool" do
    assert {:ok, schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])
    model = hopscotch_model("google-aistudio/gemini-4-neon")

    assert {:ok, request} =
             Hopscotch.prepare_request(:object, model, "Return an answer",
               compiled_schema: schema
             )

    body = request |> Hopscotch.encode_body() |> ReqLLM.Test.Helpers.json_body()
    assert body["tool_choice"]["function"]["name"] == "structured_output"
  end

  test "streams a GLM object without forcing a named function" do
    server =
      start_supervised!(
        {Bandit,
         plug: {&stream_object/2, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    schema = [answer: [type: :string, required: true]]

    assert {:ok, stream} =
             ReqLLM.stream_object(hopscotch_model(), "Return an answer", schema,
               api_key: "test-key",
               base_url: "http://127.0.0.1:#{port}/v1"
             )

    assert {:ok, response} = ReqLLM.StreamResponse.to_response(stream)
    assert response.object == %{"answer" => "ok"}
    assert_received {:request, "/v1/chat/completions", body}
    assert body["stream"] == true
    assert body["model"] == "z-ai/glm-5.3"
    assert body["tool_choice"] == "required"
    assert [%{"function" => %{"name" => "structured_output"}}] = body["tools"]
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

  defp stream_object(conn, owner) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    send(owner, {:request, conn.request_path, Jason.decode!(body)})

    call = %{
      index: 0,
      id: "call_1",
      type: "function",
      function: %{name: "structured_output", arguments: Jason.encode!(%{answer: "ok"})}
    }

    chunk = Jason.encode!(%{choices: [%{index: 0, delta: %{tool_calls: [call]}}]})
    done = Jason.encode!(%{choices: [%{index: 0, delta: %{}, finish_reason: "tool_calls"}]})

    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.send_resp(200, "data: #{chunk}\n\ndata: #{done}\n\ndata: [DONE]\n\n")
  end
end

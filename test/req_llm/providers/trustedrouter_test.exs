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

  test "uses one reasoning control on both chat transports" do
    model = trustedrouter_model()

    for {opts, fields} <- [
          {[reasoning_effort: :default], %{}},
          {[reasoning_effort: :low], %{"reasoning_effort" => "low"}},
          {[reasoning_effort: :low, provider_options: [reasoning: %{effort: "high"}]],
           %{"reasoning" => %{"effort" => "high"}}}
        ] do
      assert {:ok, request} = TrustedRouter.prepare_request(:chat, model, "Hello", opts)
      assert {:ok, stream} = TrustedRouter.attach_stream(model, context_fixture(), opts, :finch)

      for body <- [
            ReqLLM.Test.Helpers.json_body(TrustedRouter.encode_body(request)),
            Jason.decode!(stream.body)
          ] do
        assert Map.take(body, ["reasoning_effort", "reasoning"]) == fields
      end
    end
  end

  test "sends the privacy requirement on chat and streaming requests" do
    opts = [
      api_key: "test-key",
      provider_options: [
        provider: %{min_privacy: "confidential"},
        deidentify: true,
        tags: %{"team" => "support"}
      ]
    ]

    model = trustedrouter_model()
    assert {:ok, request} = TrustedRouter.prepare_request(:chat, model, "Hello", opts)
    assert {:ok, stream} = TrustedRouter.attach_stream(model, context_fixture(), opts, :finch)

    for body <- [
          ReqLLM.Test.Helpers.json_body(TrustedRouter.encode_body(request)),
          Jason.decode!(stream.body)
        ] do
      assert body["provider"] == %{"min_privacy" => "confidential"}
      assert body["deidentify"] == true
      assert body["tags"] == %{"team" => "support"}
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             TrustedRouter.prepare_request(:embedding, model, ["Hello"], opts)
  end

  test "exposes opt-in inference receipts as metadata, not generated content" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-inference-receipt") == ["true"]

      conn
      |> Plug.Conn.put_resp_header("x-inference-receipt", "example-receipt")
      |> Req.Test.json(%{choices: [%{message: %{role: "assistant", content: "Hi"}}]})
    end)

    opts = [
      api_key: "test-key",
      req_http_options: [plug: {Req.Test, __MODULE__}, headers: [{"x-inference-receipt", "true"}]]
    ]

    model = trustedrouter_model()
    assert {:ok, result} = ReqLLM.generate_text(model, "Hello", opts)
    assert ReqLLM.Response.text(result) == "Hi"
    assert result.provider_meta["inference_receipt"] == "example-receipt"
    assert {:ok, stream} = TrustedRouter.attach_stream(model, context_fixture(), opts, :finch)
    assert {"x-inference-receipt", "true"} in stream.headers
    receipt = %{"signature" => "example"}
    event = %{data: %{"choices" => [], "inference_receipt" => receipt}}

    assert [%{metadata: %{provider_meta: %{"inference_receipt" => ^receipt}}}] =
             TrustedRouter.decode_stream_event(event, model)
  end

  test "keeps the selected route and distinguishes reported microdollars from unknown cost" do
    model = trustedrouter_model()
    route = %{"selected_endpoint" => "example", "fallback_attempt_count" => 1}
    usage = %{"prompt_tokens" => 7, "completion_tokens" => 2}
    body = %{"choices" => [], "trustedrouter" => %{"routing" => route}, "usage" => usage}

    assert {:ok, response} = ReqLLM.Response.decode_response(body, model)
    assert response.provider_meta["trustedrouter"]["routing"] == route
    refute Map.has_key?(response.usage, :provider_cost)

    assert {:ok, free} =
             ReqLLM.Response.decode_response(
               put_in(body, ["usage", "cost_microdollars"], 0),
               model
             )

    assert free.usage.total_cost == 0

    data = put_in(body, ["usage", "total_cost_microdollars"], 1250)

    assert [
             %{metadata: %{provider_meta: %{"trustedrouter" => %{"routing" => ^route}}}},
             %{metadata: %{terminal?: true, usage: streamed}}
           ] = TrustedRouter.decode_stream_event(%{data: data}, model)

    assert ReqLLM.Usage.normalize(streamed).provider_cost.cost == 0.00125
  end

  test "encodes a batch of embedding inputs" do
    assert {:ok, request} =
             TrustedRouter.prepare_request(:embedding, trustedrouter_model(), ["a", "b"], [])

    assert request.url.path == "/embeddings"
    assert TrustedRouter.build_body(request).input == ["a", "b"]
  end

  test "reports the speech charge from the header without altering audio" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("x-usage-cost", "0.0012")
      |> Plug.Conn.send_resp(200, "audio")
    end)

    model = %{provider: :trustedrouter, id: "x-ai/grok-voice-tts-1.0"}

    assert {:ok, response} =
             ReqLLM.speak_detailed(model, "Hello",
               voice: "eve",
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__}]
             )

    assert response.result.audio == "audio"
    assert response.call_metadata.usage.total_cost == 0.0012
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

  test "generates images without injecting an unsupported output format" do
    model = %{provider: :trustedrouter, id: "google/gemini-3.1-flash-image"}

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/images"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]
      assert Plug.Conn.get_req_header(conn, "x-title") == []

      assert conn.body_params == %{
               "model" => model.id,
               "prompt" => "A boat",
               "resolution" => "1K",
               "aspect_ratio" => "16:9",
               "provider" => %{"only" => ["google"]}
             }

      Req.Test.json(conn, %{
        data: [%{b64_json: Base.encode64("image bytes"), media_type: "image/jpeg"}],
        usage: %{prompt_tokens: 12, completion_tokens: 1120, cost: 0.070902}
      })
    end)

    opts = [api_key: "test-key", req_http_options: [plug: {Req.Test, __MODULE__}]]

    assert {:ok, response} =
             ReqLLM.generate_image(
               model,
               "A boat",
               opts ++
                 [
                   aspect_ratio: "16:9",
                   provider_options: [resolution: "1K", provider: %{only: ["google"]}]
                 ]
             )

    assert [%{data: "image bytes", media_type: "image/jpeg"}] = ReqLLM.Response.images(response)
    assert %{input_tokens: 12, output_tokens: 1120, total_cost: 0.070902} = response.usage

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.generate_image(model, "Edit", opts ++ [source_image: "bytes"])
  end

  test "submits an idempotent video job and polls for a same-host authenticated download" do
    model = %{
      provider: :trustedrouter,
      id: "bytedance/seedance-2.5",
      modalities: %{input: [:text], output: [:video]}
    }

    opts = [api_key: "test-key", req_http_options: [plug: {Req.Test, __MODULE__}]]

    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-title") == []
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]

      case {conn.method, conn.request_path} do
        {"POST", "/v1/videos"} ->
          assert [key] = Plug.Conn.get_req_header(conn, "idempotency-key")
          assert key != ""

          assert conn.body_params == %{
                   "model" => model.id,
                   "prompt" => "A sailboat",
                   "duration" => 5,
                   "aspect_ratio" => "16:9",
                   "resolution" => "720p",
                   "generate_audio" => false,
                   "frame_images" => [
                     %{"frame_type" => "first_frame", "image_url" => "https://example.org/a.jpg"}
                   ]
                 }

          conn |> Plug.Conn.put_status(202) |> Req.Test.json(%{id: "job-1", status: "pending"})

        {"GET", "/v1/videos/job-1"} ->
          Req.Test.json(conn, %{
            id: "job-1",
            status: "completed",
            unsigned_urls: ["/v1/videos/job-1/content"]
          })

        {"GET", "/v1/videos/job-2"} ->
          Req.Test.json(conn, %{id: "job-2", status: "failed", error: "video generation failed"})
      end
    end)

    content = [prompt: "A sailboat", first_frame_image: "https://example.org/a.jpg"]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.generate_video(model, content, opts ++ [callback_url: "https://example.org"])

    assert {:ok, %{task_id: id, status: :queued}} =
             ReqLLM.generate_video(
               model,
               content,
               opts ++
                 [
                   duration: 5,
                   ratio: "16:9",
                   resolution: "720p",
                   provider_options: [generate_audio: false]
                 ]
             )

    assert {:ok,
            %{status: :succeeded, url: "https://api.trustedrouter.com/v1/videos/job-1/content"}} =
             ReqLLM.wait_video(model, id, opts)

    assert {:ok, %{status: :failed, error: "video generation failed"}} =
             ReqLLM.query_video(model, "job-2", opts)

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} = ReqLLM.query_video(model, "../key", opts)
  end

  test "evaluates named questions with explicit Decisions metadata and keeps the raw routing record" do
    model = %{
      provider: :trustedrouter,
      id: "decision-example",
      capabilities: %{evaluate: true},
      execution: %{
        evaluate: %{
          supported: true,
          family: "openrouter_decisions",
          wire_protocol: "openrouter_decisions",
          path: "/v1/evaluate",
          provider_model_id: "trustedrouter/trev-1.0"
        }
      }
    }

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/evaluate"
      assert Plug.Conn.get_req_header(conn, "x-title") == []
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]

      assert %{
               "state" => %{"days" => 2},
               "model" => "trustedrouter/trev-1.0",
               "questions" => %{"late" => %{"type" => "noul"}},
               "max_tokens" => 512,
               "reasoning" => %{"effort" => "high"}
             } = conn.body_params

      Req.Test.json(conn, %{
        model: "trustedrouter/trev-1.0",
        answers: %{late: %{type: "noul", noul: 0.93}},
        usage: %{inputTokens: 519, outputTokens: 229},
        trustedrouter: %{routing: %{selected_provider: "trustedrouter"}}
      })
    end)

    questions = %{late: %{type: :boolean, instructions: "Is the delivery late?"}}

    assert {:ok, result} =
             ReqLLM.evaluate(model, %{days: 2}, questions,
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__}],
               provider_options: [max_tokens: 512, reasoning: %{effort: "high"}]
             )

    assert result.object["late"] == %{"type" => "boolean", "probability" => 0.93}
    assert %{input_tokens: 519, output_tokens: 229} = result.usage
    raw = result.provider_meta.raw_response
    assert raw["trustedrouter"]["routing"]["selected_provider"] == "trustedrouter"
    assert {:ok, decoded} = ReqLLM.Response.decode_response(raw, model)
    assert decoded.object == result.object

    Req.Test.expect(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("x-should-retry", "false")
      |> Plug.Conn.put_status(502)
      |> Req.Test.json(%{error: %{message: "Answer failed verification"}})
    end)

    assert {:error, %{status: 502}} =
             ReqLLM.evaluate(model, "Late", questions,
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__}]
             )
  end

  test "rejects every unsupported operation with an accurate error" do
    for operation <- [
          :ocr,
          :video_upload,
          :video_retrieve,
          :compact,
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
               "Supported operations: [:chat, :object, :embedding, :speech, :transcription, :rerank, :image, :video, :video_query, :evaluate]"
    end
  end
end

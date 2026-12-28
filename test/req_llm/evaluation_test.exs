defmodule ReqLLM.EvaluationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.TypeSafe
  alias ReqLLM.Response

  @questions %{
    department: %{
      type: :choice,
      instructions: "Which team should handle this?",
      criteria: %{billing: "Billing and refunds", support: "Other requests"}
    },
    severity: %{
      type: :score,
      instructions: "How severe is this?",
      criteria: ["low", "medium", "high"]
    },
    urgent: %{type: :boolean, instructions: "Is this urgent?"}
  }

  test "evaluates one structured state and keeps all TypeSafe answer data" do
    Req.Test.stub(__MODULE__.Success, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/systemone"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]

      assert conn.body_params == %{
               "model" => "jev-latest",
               "state" => %{"ticket" => "Please refund me today"},
               "questions" => %{
                 "department" => %{
                   "type" => "choice",
                   "instructions" => "Which team should handle this?",
                   "criteria" => %{
                     "billing" => "Billing and refunds",
                     "support" => "Other requests"
                   }
                 },
                 "severity" => %{
                   "type" => "score",
                   "instructions" => "How severe is this?",
                   "criteria" => ["low", "medium", "high"]
                 },
                 "urgent" => %{"type" => "noul", "instructions" => "Is this urgent?"}
               }
             }

      Req.Test.json(conn, %{
        "model" => "jev-1.13.0",
        "answers" => %{
          "department" => %{
            "type" => "choice",
            "choice" => "billing",
            "probabilities" => %{"billing" => 0.9, "support" => 0.1},
            "confidence" => 0.8
          },
          "severity" => %{
            "type" => "score",
            "score" => 1.2,
            "legend" => %{"0" => "low", "1" => "medium", "2" => "high"},
            "probabilities" => %{"0" => 0.1, "1" => 0.6, "2" => 0.3},
            "confidence" => 0.6
          },
          "urgent" => %{"type" => "noul", "noul" => 0.93}
        },
        "usage" => %{"input_tokens" => 100, "output_tokens" => 20}
      })
    end)

    assert {:ok, %Response{} = result} =
             ReqLLM.evaluate(
               "typesafe:jev-latest",
               %{ticket: "Please refund me today"},
               @questions,
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.Success}]
             )

    assert result.model == "jev-1.13.0"
    assert String.starts_with?(result.id, "eval-")
    assert result.context.messages == []
    assert result.message == nil
    assert Response.text(result) == nil
    assert Response.object(result) == result.object
    assert result.object["department"]["choice"] == "billing"
    assert result.object["department"]["probabilities"]["billing"] == 0.9
    assert result.object["department"]["confidence"] == 0.8
    assert result.object["severity"]["score"] == 1.2
    assert result.object["severity"]["legend"]["2"] == "high"
    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.93}
    assert result.provider_meta.operation == :evaluate

    assert result.provider_meta.raw_response["answers"]["urgent"] == %{
             "type" => "noul",
             "noul" => 0.93
           }

    assert Response.usage(result) == result.usage
    assert result.usage.input_tokens == 100
    assert result.usage.output_tokens == 20

    assert {:ok, %Response{} = decoded} =
             Response.decode_response(result.provider_meta.raw_response, "typesafe:jev-latest")

    assert decoded.object == result.object
  end

  test "rejects colliding evaluation question names before sending a request" do
    questions = %{"route" => %{type: :boolean, instructions: "Second"}, route: @questions.urgent}

    opts = [
      api_key: "fixture-only",
      req_http_options: [plug: fn _conn -> flunk("unexpected HTTP") end]
    ]

    for model <- ["typesafe:jev-latest", "openrouter:typesafe/jev-1.13"] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate(model, "Please refund me", questions, opts)

      assert message =~ "question name collision after string normalization"
    end
  end

  test "resolves each Jev spec from LLMDB as an evaluation-only model" do
    for id <- ["jev-latest", "jev-preview", "jev-1.13.0"] do
      assert {:ok, model} = ReqLLM.model("typesafe:" <> id)
      assert model.provider == :typesafe
      assert model.id == id
      assert LLMDB.Model.spec(model) == "typesafe:" <> id
      assert model.capabilities.evaluate == true
      assert model.capabilities.chat == false
      assert model.capabilities.streaming.text == false
      assert model.execution.evaluate.path == "/v1/systemone"
    end

    assert {:ok, TypeSafe} = ReqLLM.provider(:typesafe)

    assert {:ok, inline_model} = ReqLLM.model(%{provider: :typesafe, id: "jev-preview"})
    assert inline_model.capabilities.chat == false
    assert inline_model.capabilities.streaming.text == false
  end

  test "calls OpenRouter Decisions with choice, score, and boolean questions" do
    Req.Test.stub(__MODULE__.OpenRouterSuccess, fn conn ->
      assert conn.method == "POST"
      assert conn.host == "openrouter.ai"
      assert conn.request_path == "/api/alpha/decisions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer openrouter-test-key"]

      assert conn.body_params == %{
               "model" => "typesafe/jev-1.13",
               "state" => %{"ticket" => "Please refund me today"},
               "provider" => %{"zdr" => true},
               "questions" => %{
                 "department" => %{
                   "type" => "choice",
                   "instructions" => "Which team should handle this?",
                   "criteria" => %{
                     "billing" => "Billing and refunds",
                     "support" => "Other requests"
                   }
                 },
                 "severity" => %{
                   "type" => "score",
                   "instructions" => "How severe is this?",
                   "criteria" => ["low", "medium", "high"]
                 },
                 "urgent" => %{"type" => "noul", "instructions" => "Is this urgent?"}
               }
             }

      Req.Test.json(conn, %{
        "id" => "gen-jev-test",
        "model" => "typesafe/jev-1.13",
        "provider" => "TypeSafe AI",
        "answers" => %{
          "department" => %{
            "type" => "choice",
            "choice" => "billing",
            "probabilities" => %{"billing" => 0.9, "support" => 0.1},
            "confidence" => 0.8
          },
          "severity" => %{
            "type" => "score",
            "score" => 1.2,
            "legend" => %{"0" => "low", "1" => "medium", "2" => "high"},
            "probabilities" => %{"0" => 0.1, "1" => 0.6, "2" => 0.3},
            "confidence" => 0.6
          },
          "urgent" => %{"type" => "noul", "noul" => 0.93}
        },
        "usage" => %{"input_tokens" => 100, "output_tokens" => 20, "cost" => 0.0042}
      })
    end)

    assert {:ok, %Response{} = result} =
             ReqLLM.evaluate(
               "openrouter:typesafe/jev-1.13",
               %{ticket: "Please refund me today"},
               @questions,
               api_key: "openrouter-test-key",
               provider_options: [openrouter_provider: %{zdr: true}],
               req_http_options: [plug: {Req.Test, __MODULE__.OpenRouterSuccess}]
             )

    assert {:ok, decoded} =
             Response.decode_response(
               result.provider_meta.raw_response,
               "openrouter:typesafe/jev-1.13"
             )

    assert decoded.object == result.object
    assert result.id == "gen-jev-test"
    assert result.model == "typesafe/jev-1.13"
    assert result.object["department"]["choice"] == "billing"
    assert result.object["department"]["probabilities"]["billing"] == 0.9
    assert result.object["severity"]["score"] == 1.2
    assert result.object["severity"]["legend"]["2"] == "high"
    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.93}
    assert result.usage.input_tokens == 100
    assert result.usage.output_tokens == 20
    assert result.usage.total_tokens == 120
    assert result.provider_meta.provider == :openrouter
    assert result.provider_meta.raw_response["provider"] == "TypeSafe AI"
    assert result.provider_meta.raw_response["usage"]["cost"] == 0.0042
  end

  test "preserves the moving OpenRouter model ID" do
    Req.Test.stub(__MODULE__.OpenRouterMoving, fn conn ->
      assert conn.request_path == "/api/alpha/decisions"
      assert conn.body_params["model"] == "~typesafe/jev-latest"
      refute Map.has_key?(conn.body_params, "provider")

      Req.Test.json(conn, %{
        "model" => "typesafe/jev-1.13",
        "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.75}},
        "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
      })
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(
               "openrouter:~typesafe/jev-latest",
               "urgent request",
               %{urgent: @questions.urgent},
               api_key: "openrouter-test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.OpenRouterMoving}]
             )

    assert result.model == "typesafe/jev-1.13"
    assert result.object["urgent"]["probability"] == 0.75
  end

  test "calls OpenAI Decisions through the public evaluation API" do
    Req.Test.stub(__MODULE__.OpenAIDecisions, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/decisions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer openai-test-key"]

      assert conn.body_params == %{
               "model" => "gpt-6-luna",
               "input" => ~s({"ticket":"Please refund me today"}),
               "safety_identifier" => "tenant-123",
               "questions" => [
                 %{
                   "name" => "department",
                   "type" => "choice",
                   "instructions" => "Which team should handle this?",
                   "choices" => [
                     %{"description" => "Billing and refunds", "value" => "billing"},
                     %{"description" => "Other requests", "value" => "support"}
                   ]
                 },
                 %{
                   "name" => "severity",
                   "type" => "score",
                   "instructions" => "How severe is this?",
                   "levels" => [
                     %{"label" => "low"},
                     %{"label" => "medium"},
                     %{"label" => "high"}
                   ]
                 },
                 %{
                   "name" => "urgent",
                   "type" => "predicate",
                   "instructions" => "Is this urgent?"
                 }
               ]
             }

      Req.Test.json(conn, openai_decisions_body())
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               %{ticket: "Please refund me today"},
               @questions,
               api_key: "openai-test-key",
               provider_options: [openai: [safety_identifier: "tenant-123"]],
               req_http_options: [plug: {Req.Test, __MODULE__.OpenAIDecisions}]
             )

    assert result.object["department"]["choice"] == "billing"
    assert result.object["severity"]["score"] == 1.0
    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.91}
    assert result.usage.compute_units == 3
    refute result.usage.billing_usage_complete
    assert result.provider_meta["api_type"] == "decisions"
    assert result.provider_meta.raw_response["future_field"] == true

    assert {:ok, decoded} =
             Response.decode_response(result.provider_meta.raw_response, "openai:gpt-6-luna")

    assert decoded.object == result.object
  end

  test "sends context state with images to OpenAI Decisions as input messages" do
    Req.Test.stub(__MODULE__.OpenAIDecisionsContext, fn conn ->
      assert conn.body_params["input"] == [
               %{
                 "role" => "user",
                 "content" => [
                   %{"type" => "input_text", "text" => "Is this ticket a refund request?"},
                   %{"type" => "input_image", "image_url" => "data:image/png;base64,iVBORw=="}
                 ]
               }
             ]

      Req.Test.json(conn, openai_decisions_body())
    end)

    context =
      ReqLLM.Context.new([
        ReqLLM.Context.user([
          ReqLLM.Message.ContentPart.text("Is this ticket a refund request?"),
          ReqLLM.Message.ContentPart.image(<<137, 80, 78, 71>>, "image/png")
        ])
      ])

    assert {:ok, result} =
             ReqLLM.evaluate("openai:gpt-6-luna", context, @questions,
               api_key: "openai-test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.OpenAIDecisionsContext}]
             )

    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.91}
  end

  test "sends a context state's images to TypeSafe as assets, referenced in order" do
    test_pid = self()

    Req.Test.stub(__MODULE__.TypeSafeContext, fn conn ->
      send(test_pid, {:request, conn.body_params, conn.req_headers})

      Req.Test.json(conn, %{
        "model" => "jev-1.13.0",
        "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.91}},
        "usage" => %{"input_tokens" => 900, "output_tokens" => 2}
      })
    end)

    context =
      ReqLLM.Context.new([
        ReqLLM.Context.user([
          ReqLLM.Message.ContentPart.text("Page 1:"),
          ReqLLM.Message.ContentPart.image("png-bytes", "image/png"),
          ReqLLM.Message.ContentPart.text("Page 2:"),
          ReqLLM.Message.ContentPart.image("jpeg-bytes", "image/jpeg")
        ])
      ])

    assert {:ok, result} =
             ReqLLM.evaluate(
               "typesafe:jev-1.13.0",
               context,
               %{urgent: %{type: :boolean, instructions: "Is this urgent?"}},
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.TypeSafeContext}]
             )

    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.91}

    assert_received {:request, body, headers}
    assert {"typesafe-danger-zone-images", "true"} in headers

    assert [%{"role" => "user", "content" => ["Page 1:", first, "Page 2:", second]}] =
             body["state"]

    assert first != second
    assert first =~ ~r/\Aimage-1-[0-9a-f]{16}\z/

    assert {:ok, _result} =
             ReqLLM.evaluate(
               "typesafe:jev-1.13.0",
               context,
               %{urgent: %{type: :boolean, instructions: "Is this urgent?"}},
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.TypeSafeContext}]
             )

    assert_received {:request, ^body, _headers}

    assert body["assets"] == %{
             first => %{
               "type" => "image",
               "format" => "png",
               "data_base64" => Base.encode64("png-bytes")
             },
             second => %{
               "type" => "image",
               "format" => "jpg",
               "data_base64" => Base.encode64("jpeg-bytes")
             }
           }
  end

  test "keeps literal TypeSafe image references in messages and questions as text" do
    image = ReqLLM.Message.ContentPart.image(<<255, 216, 255>>, "image/jpeg")

    prepare = fn messages, questions ->
      input = %{state: ReqLLM.Context.new(messages), questions: questions}

      assert {:ok, request} =
               TypeSafe.prepare_request(:evaluate, "typesafe:jev-1.13.0", input,
                 api_key: "test-key"
               )

      TypeSafe.build_body(request)
    end

    user = ReqLLM.Context.user([image])
    [reference] = Map.keys(prepare.([user], @questions).assets)
    literal = "Keep #{reference} as text."

    for {text, questions} <- [
          {literal, @questions},
          {"Inspect the image.", put_in(@questions, [:urgent, :instructions], literal)},
          {"Inspect the image.", put_in(@questions, [:department, :criteria, :billing], literal)}
        ] do
      messages = [ReqLLM.Context.system(text), user, ReqLLM.Context.assistant("Done."), user]
      body = prepare.(messages, questions)

      assert [
               %{"role" => "system", "content" => [^text]},
               %{"role" => "user", "content" => [first]},
               %{"role" => "assistant", "content" => ["Done."]},
               %{"role" => "user", "content" => [second]}
             ] = body.state

      assert first != second
      assert Map.fetch!(body.assets, first) == Map.fetch!(body.assets, second)
      assert body.questions == ReqLLM.Evaluation.Codec.normalize_questions(questions)
      refute Enum.any?(Map.keys(body.assets), &String.contains?(literal, &1))
      assert prepare.(messages, questions) == body
    end
  end

  test "sends TypeSafe no assets and no images header for a state without images" do
    test_pid = self()

    Req.Test.stub(__MODULE__.TypeSafeTextContext, fn conn ->
      send(test_pid, {:request, conn.body_params, conn.req_headers})

      Req.Test.json(conn, %{
        "model" => "jev-1.13.0",
        "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.2}},
        "usage" => %{"input_tokens" => 20, "output_tokens" => 2}
      })
    end)

    context = ReqLLM.Context.new([ReqLLM.Context.user("Please refund me")])

    assert {:ok, _result} =
             ReqLLM.evaluate(
               "typesafe:jev-1.13.0",
               context,
               %{urgent: %{type: :boolean, instructions: "Is this urgent?"}},
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.TypeSafeTextContext}]
             )

    assert_received {:request, body, headers}
    assert body["state"] == [%{"role" => "user", "content" => ["Please refund me"]}]
    refute Map.has_key?(body, "assets")
    refute List.keymember?(headers, "typesafe-danger-zone-images", 0)
  end

  test "rejects TypeSafe context images it cannot send before HTTP" do
    no_http = [plug: fn _conn -> flunk("unexpected HTTP request") end]
    questions = %{urgent: %{type: :boolean, instructions: "Is this urgent?"}}

    for {part, expected} <- [
          {ReqLLM.Message.ContentPart.image("gif-bytes", "image/gif"), "PNG and JPEG"},
          {ReqLLM.Message.ContentPart.image(<<>>), "non-empty"},
          {%ReqLLM.Message.ContentPart{type: :image}, "non-empty"},
          {ReqLLM.Message.ContentPart.image_url("https://example.com/a.png"), "not by URL"}
        ] do
      context = ReqLLM.Context.new([ReqLLM.Context.user([part])])

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate("typesafe:jev-1.13.0", context, questions,
                 api_key: "test-key",
                 req_http_options: no_http
               )

      assert message =~ expected
    end
  end

  test "rejects unsupported TypeSafe messages before HTTP" do
    image = ReqLLM.Message.ContentPart.image("png-bytes")

    for messages <- [
          nil,
          [],
          [ReqLLM.Context.user([])],
          [ReqLLM.Context.system([image])],
          [ReqLLM.Context.assistant([image])],
          [ReqLLM.Context.assistant("Check", tool_calls: [{"check", %{}}])],
          [ReqLLM.Context.tool_result("id", "Done")]
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               ReqLLM.evaluate("typesafe:jev-1.13.0", ReqLLM.Context.new(messages), @questions,
                 api_key: "test-key",
                 req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
               )
    end
  end

  test "rejects TypeSafe context text that is not valid UTF-8 before HTTP" do
    for role <- [:user, :system, :assistant] do
      context = ReqLLM.Context.new([ReqLLM.Context.text(role, <<255>>)])

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate("typesafe:jev-1.13.0", context, @questions,
                 api_key: "test-key",
                 req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
               )

      assert message =~ "valid UTF-8"
    end
  end

  test "rejects context state for evaluators that take only text or JSON before HTTP" do
    context = ReqLLM.Context.new([ReqLLM.Context.user("Please refund me")])

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             ReqLLM.evaluate("openrouter:typesafe/jev-1.13", context, @questions,
               api_key: "test-key",
               req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
             )

    assert message =~ "ReqLLM.Context state requires OpenAI Decisions"
  end

  test "rejects invalid OpenAI Decisions input before authentication or HTTP" do
    no_http = [plug: fn _conn -> flunk("unexpected HTTP request") end]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: collision}} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               "text",
               %{"risk" => @questions.urgent, risk: @questions.urgent},
               req_http_options: no_http
             )

    assert collision =~ "question name collision"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: safety}} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               "text",
               %{urgent: @questions.urgent},
               provider_options: [safety_identifier: String.duplicate("x", 129)],
               req_http_options: no_http
             )

    assert safety =~ "safety_identifier"
  end

  test "lists only evaluation specs with a callable adapter" do
    assert ReqLLM.evaluation_models() == [
             "azure:microsoft-decision-1",
             "google:gemini-decision-1",
             "openai:gpt-6-luna",
             "openrouter:typesafe/jev-1.13",
             "openrouter:~typesafe/jev-latest",
             "trustedrouter:trustedrouter/trev-1.0",
             "typesafe:jev-1.13.0",
             "typesafe:jev-latest",
             "typesafe:jev-preview"
           ]

    for spec <- ReqLLM.evaluation_models() do
      assert {:ok, model} = LLMDB.model(spec)
      assert model.capabilities.evaluate == true
      assert model.execution.evaluate.supported == true
    end
  end

  defp openai_decisions_body do
    %{
      "model" => "gpt-6-luna",
      "answers" => [
        %{
          "name" => "department",
          "type" => "choice",
          "choice" => "billing",
          "confidence" => 0.8,
          "probabilities" => [
            %{"value" => "billing", "probability" => 0.8},
            %{"value" => "support", "probability" => 0.2}
          ]
        },
        %{
          "name" => "severity",
          "type" => "score",
          "score" => 1.0,
          "confidence" => 0.7,
          "probabilities" => [
            %{"label" => "low", "value" => 0, "probability" => 0.1},
            %{"label" => "medium", "value" => 1, "probability" => 0.7},
            %{"label" => "high", "value" => 2, "probability" => 0.2}
          ]
        },
        %{"name" => "urgent", "type" => "predicate", "probability" => 0.91}
      ],
      "usage" => %{"input_tokens" => 20, "output_tokens" => 3, "compute_units" => 3},
      "future_field" => true
    }
  end

  test "rejects unknown models, non-evaluation models, and missing adapters before HTTP" do
    no_http = [plug: fn _conn -> flunk("unexpected HTTP request") end]
    opts = [req_http_options: no_http]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: unknown}} =
             ReqLLM.evaluate("openrouter:unlisted-jev", "text", @questions, opts)

    assert unknown =~ "Unknown evaluation model spec"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: unknown_typesafe}} =
             ReqLLM.evaluate("typesafe:unlisted-jev", "text", @questions, opts)

    assert unknown_typesafe =~ "Unknown evaluation model spec"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: unsupported}} =
             ReqLLM.evaluate("openrouter:openai/gpt-4", "text", @questions, opts)

    assert unsupported =~ "does not support evaluation"

    spoofed_catalog_model = %{
      provider: :openrouter,
      id: "openai/gpt-4",
      capabilities: %{evaluate: true},
      execution: %{
        evaluate: %{
          supported: true,
          family: "openrouter_decisions",
          wire_protocol: "openrouter_decisions",
          path: "/api/alpha/decisions",
          provider_model_id: "openai/gpt-4"
        }
      }
    }

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: spoofed_error}} =
             ReqLLM.evaluate(spoofed_catalog_model, "text", @questions, opts)

    assert spoofed_error =~ "does not support evaluation"

    inline_gateway = %{
      provider: :openai,
      id: "unlisted-evaluator",
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: "custom_decisions",
          wire_protocol: "custom_decisions",
          path: "/decisions",
          provider_model_id: "unlisted-evaluator"
        }
      }
    }

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: missing_adapter}} =
             ReqLLM.evaluate(inline_gateway, "text", @questions, opts)

    assert missing_adapter =~ "No evaluation adapter"
    assert missing_adapter =~ "custom_decisions"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: cloudflare_error}} =
             ReqLLM.evaluate("cloudflare_workers_ai:typesafe/jev", "text", @questions, opts)

    if base_catalog_model?(:cloudflare_workers_ai, "typesafe/jev") do
      assert cloudflare_error =~ "No evaluation adapter"
      assert cloudflare_error =~ "cloudflare_ai_run"
    else
      assert cloudflare_error =~ "Unknown evaluation model spec"
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: vercel_error}} =
             ReqLLM.evaluate("vercel:typesafe-ai/jev", "text", @questions, opts)

    if base_catalog_model?(:vercel, "typesafe-ai/jev") do
      assert vercel_error =~ "Catalog-only evaluation model"
    else
      assert vercel_error =~ "Unknown evaluation model spec"
    end
  end

  test "accepts a full inline spec for an unlisted OpenRouter evaluation model" do
    inline_model = %{
      provider: :openrouter,
      id: "typesafe/jev-next",
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: "openrouter_decisions",
          wire_protocol: "openrouter_decisions",
          path: "/api/alpha/decisions",
          provider_model_id: "typesafe/jev-next"
        }
      }
    }

    Req.Test.stub(__MODULE__.OpenRouterInline, fn conn ->
      assert conn.body_params["model"] == "typesafe/jev-next"

      Req.Test.json(conn, %{
        "model" => "typesafe/jev-next",
        "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.4}},
        "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
      })
    end)

    for model <- [inline_model, ReqLLM.model!(inline_model)] do
      assert {:ok, result} =
               ReqLLM.evaluate(model, "text", %{urgent: @questions.urgent},
                 api_key: "openrouter-test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__.OpenRouterInline}]
               )

      assert result.object["urgent"]["probability"] == 0.4
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: unknown}} =
             ReqLLM.evaluate(
               %{provider: :openrouter, id: "typesafe/jev-next"},
               "text",
               @questions,
               req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
             )

    assert unknown =~ "Unknown evaluation model spec"
  end

  test "returns a response error for malformed OpenRouter Decisions data" do
    Req.Test.stub(__MODULE__.OpenRouterMalformed, fn conn ->
      assert conn.request_path == "/api/alpha/decisions"
      Req.Test.json(conn, %{"answers" => %{}})
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 200}} =
             ReqLLM.evaluate("openrouter:typesafe/jev-1.13", "text", @questions,
               api_key: "openrouter-test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.OpenRouterMalformed}]
             )
  end

  test "rejects context state with invalid UTF-8 before a request" do
    alias ReqLLM.Message.ContentPart

    parts = [
      ContentPart.text(<<255>>),
      ContentPart.image_url("https://example.com/" <> <<255>> <> ".png"),
      ContentPart.image("png-bytes", "image/" <> <<255>>),
      %ContentPart{type: :file, file_id: <<255>>, media_type: "application/pdf"}
    ]

    for spec <- ["openai:gpt-6-luna", "google:gemini-decision-1"], part <- parts do
      context = ReqLLM.Context.new([ReqLLM.Context.user([ContentPart.text("Page 1:"), part])])

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate(spec, context, @questions,
                 api_key: "test-key",
                 req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
               )

      assert message =~ "valid UTF-8"
    end
  end

  test "rejects invalid state and questions before a request" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.evaluate("typesafe:jev-latest", 123, @questions, api_key: "test-key")

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.evaluate("typesafe:jev-latest", "text", %{}, api_key: "test-key")
  end

  test "uses a Zoi schema for evaluation options" do
    schema = ReqLLM.Evaluation.schema()
    assert %Zoi.Types.Keyword{} = schema

    assert {:ok, opts} =
             Zoi.parse(schema,
               api_key: "test-key",
               base_url: "https://api.typesafe.ai",
               receive_timeout: 1_000,
               total_timeout: :infinity,
               max_retries: 0,
               provider_options: [openrouter_provider: %{zdr: true}],
               req_http_options: [plug: {Req.Test, __MODULE__.Success}],
               fixture: {:typesafe, "basic"},
               telemetry: %{test: true}
             )

    assert opts[:total_timeout] == :infinity
    assert opts[:provider_options] == [openrouter_provider: %{zdr: true}]
    assert opts[:req_http_options] == [plug: {Req.Test, __MODULE__.Success}]
    assert opts[:telemetry] == %{test: true}
    assert {:ok, [telemetry: [test: true]]} = Zoi.parse(schema, telemetry: [test: true])
  end

  test "rejects invalid evaluation options before a request" do
    invalid_options = [
      [receive_timeout: 0],
      [total_timeout: 0],
      [max_retries: -1],
      [provider_options: :invalid],
      [openrouter_provider: %{zdr: true}],
      [req_http_options: [1]],
      [req_http_options: [{"plug", :invalid}]],
      [fixture: {:typesafe, 123}],
      [telemetry: 123],
      [unexpected_option: true],
      [api_key: "first", api_key: "second"]
    ]

    for opts <- invalid_options do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               ReqLLM.evaluate("typesafe:jev-latest", "text", @questions, opts)
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.evaluate("typesafe:jev-latest", "text", @questions, [1])

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: provider_error}} =
             ReqLLM.evaluate("openrouter:typesafe/jev-1.13", "text", @questions,
               api_key: "openrouter-test-key",
               provider_options: [openrouter_provider: []],
               req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
             )

    assert provider_error =~ "provider_options[:openrouter_provider] must be a map"
  end

  test "reports unsupported operations without a chat request" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             TypeSafe.prepare_request(
               :chat,
               %{provider: :typesafe, id: "jev-latest"},
               "hello",
               api_key: "test-key"
             )

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.evaluate("cohere:rerank-v3.5", "text", @questions, api_key: "test-key")

    no_http = [plug: fn _conn -> flunk("unexpected HTTP request") end]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.generate_text("typesafe:jev-latest", "hello",
               api_key: "test-key",
               req_http_options: no_http
             )

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.generate_object(
               "typesafe:jev-latest",
               "hello",
               [answer: [type: :string, required: true]],
               api_key: "test-key",
               req_http_options: no_http
             )

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:http_streaming_failed, {:provider_build_failed, error}}} =
               ReqLLM.stream_text("typesafe:jev-latest", "hello", api_key: "test-key")

      assert %ReqLLM.Error.Invalid.Parameter{} = error
    end)
  end

  test "returns a response error for malformed provider data" do
    Req.Test.stub(__MODULE__.Malformed, fn conn ->
      Req.Test.json(conn, %{"answers" => %{}})
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 200}} =
             ReqLLM.evaluate("typesafe:jev-latest", "text", @questions,
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__.Malformed}]
             )
  end

  describe "input validation" do
    test "rejects option containers that are not lists" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate("typesafe:jev-latest", "text", @questions, %{api_key: "test-key"})

      assert message == ~s(opts must be a keyword list, got: %{api_key: "test-key"})
    end

    test "rejects questions that are not maps keyed by atoms or strings" do
      for questions <- [%{urgent: "Is this urgent?"}, %{1 => @questions.urgent}] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
                 ReqLLM.evaluate("typesafe:jev-latest", "text", questions, api_key: "test-key")

        assert message == "questions must map names to question maps"
      end
    end

    test "rejects state that cannot be encoded as JSON" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate("typesafe:jev-latest", %{ticket: {:refund, 1}}, @questions,
                 api_key: "test-key"
               )

      assert message == "state and questions must be JSON data"
    end

    test "rejects a string spec without a provider" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate("jev-latest", "text", @questions, api_key: "test-key")

      assert message =~ ~s(Unknown evaluation model spec "jev-latest")
    end
  end

  describe "tuple model specs" do
    test "resolve provider and ID tuples and merge tuple options" do
      plug = fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer tuple-key"]
        Req.Test.json(conn, urgent_answer_body())
      end

      opts = [req_http_options: [plug: plug]]

      assert {:ok, %Response{object: %{"urgent" => %{"probability" => 0.7}}}} =
               ReqLLM.evaluate(
                 {:typesafe, "jev-latest"},
                 "text",
                 urgent_question(),
                 [api_key: "tuple-key"] ++ opts
               )

      assert {:ok, %Response{}} =
               ReqLLM.evaluate(
                 {:typesafe, "jev-latest", api_key: "tuple-key"},
                 "text",
                 urgent_question(),
                 opts
               )
    end

    test "reject tuples naming an unknown evaluation model" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.evaluate({:typesafe, "jev-unknown"}, "text", @questions,
                 api_key: "test-key"
               )

      assert message =~ ~s(Unknown evaluation model spec "typesafe:jev-unknown")
    end
  end

  describe "evaluate!/4" do
    test "returns the response on success and raises the error otherwise" do
      plug = fn conn -> Req.Test.json(conn, urgent_answer_body()) end

      assert %Response{object: %{"urgent" => _}} =
               ReqLLM.evaluate!("typesafe:jev-latest", "text", urgent_question(),
                 api_key: "test-key",
                 req_http_options: [plug: plug]
               )

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/questions must be a non-empty map/, fn ->
        ReqLLM.evaluate!("typesafe:jev-latest", "text", %{})
      end
    end
  end

  defp urgent_question, do: Map.take(@questions, [:urgent])

  defp urgent_answer_body do
    %{
      "model" => "jev-latest",
      "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.7}},
      "usage" => %{}
    }
  end

  defp base_catalog_model?(provider, id) do
    Enum.any?(LLMDB.Catalog.snapshot().base_models, fn model ->
      model.provider == provider and model.id == id
    end)
  end
end

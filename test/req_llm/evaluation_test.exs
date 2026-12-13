defmodule ReqLLM.EvaluationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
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
    HTTPTest.stub(__MODULE__.Success, fn req ->
      assert req.method == :post
      assert Request.build_uri(req).path == "/v1/systemone"
      assert Request.get_header(req, "authorization") == "Bearer test-key"

      assert decode_body(req) == %{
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

      HTTPTest.json(%{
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
               http_options: [adapter: {HTTPTest, __MODULE__.Success}]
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
      http_options: [adapter: fn _req -> flunk("unexpected HTTP") end]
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
    HTTPTest.stub(__MODULE__.OpenRouterSuccess, fn req ->
      uri = Request.build_uri(req)
      assert req.method == :post
      assert uri.host == "openrouter.ai"
      assert uri.path == "/api/alpha/decisions"
      assert Request.get_header(req, "authorization") == "Bearer openrouter-test-key"

      assert decode_body(req) == %{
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

      HTTPTest.json(%{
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
               http_options: [adapter: {HTTPTest, __MODULE__.OpenRouterSuccess}]
             )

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
    HTTPTest.stub(__MODULE__.OpenRouterMoving, fn req ->
      body = decode_body(req)
      assert Request.build_uri(req).path == "/api/alpha/decisions"
      assert body["model"] == "~typesafe/jev-latest"
      refute Map.has_key?(body, "provider")

      HTTPTest.json(%{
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
               http_options: [adapter: {HTTPTest, __MODULE__.OpenRouterMoving}]
             )

    assert result.model == "typesafe/jev-1.13"
    assert result.object["urgent"]["probability"] == 0.75
  end

  test "calls OpenAI Decisions through the public evaluation API" do
    HTTPTest.stub(__MODULE__.OpenAIDecisions, fn req ->
      assert req.method == :post
      assert Request.build_uri(req).path == "/v1/decisions"
      assert Request.get_header(req, "authorization") == "Bearer openai-test-key"

      assert decode_body(req) == %{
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

      HTTPTest.json(openai_decisions_body())
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               %{ticket: "Please refund me today"},
               @questions,
               api_key: "openai-test-key",
               provider_options: [openai: [safety_identifier: "tenant-123"]],
               http_options: [adapter: {HTTPTest, __MODULE__.OpenAIDecisions}]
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
    HTTPTest.stub(__MODULE__.OpenAIDecisionsContext, fn req ->
      assert decode_body(req)["input"] == [
               %{
                 "role" => "user",
                 "content" => [
                   %{"type" => "input_text", "text" => "Is this ticket a refund request?"},
                   %{"type" => "input_image", "image_url" => "data:image/png;base64,iVBORw=="}
                 ]
               }
             ]

      HTTPTest.json(openai_decisions_body())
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
               http_options: [adapter: {HTTPTest, __MODULE__.OpenAIDecisionsContext}]
             )

    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.91}
  end

  test "rejects context state for evaluators other than OpenAI Decisions before HTTP" do
    context = ReqLLM.Context.new([ReqLLM.Context.user("Please refund me")])

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             ReqLLM.evaluate("typesafe:jev-latest", context, @questions,
               api_key: "test-key",
               http_options: [adapter: fn _req -> flunk("unexpected HTTP request") end]
             )

    assert message =~ "ReqLLM.Context state requires OpenAI Decisions"
  end

  test "rejects invalid OpenAI Decisions input before authentication or HTTP" do
    no_http = [adapter: fn _req -> flunk("unexpected HTTP request") end]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: collision}} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               "text",
               %{"risk" => @questions.urgent, risk: @questions.urgent},
               http_options: no_http
             )

    assert collision =~ "question name collision"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: safety}} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               "text",
               %{urgent: @questions.urgent},
               provider_options: [safety_identifier: String.duplicate("x", 129)],
               http_options: no_http
             )

    assert safety =~ "safety_identifier"
  end

  test "lists only evaluation specs with a callable adapter" do
    azure =
      if ReqLLM.Test.CatalogFixture.installed_models?(),
        do: [],
        else: ["azure:microsoft-decision-1"]

    assert ReqLLM.evaluation_models() ==
             azure ++
               [
                 "google:gemini-decision-1",
                 "openai:gpt-6-luna",
                 "openrouter:typesafe/jev-1.13",
                 "openrouter:~typesafe/jev-latest",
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
    no_http = [adapter: fn _req -> flunk("unexpected HTTP request") end]
    opts = [http_options: no_http]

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

    HTTPTest.stub(__MODULE__.OpenRouterInline, fn req ->
      assert decode_body(req)["model"] == "typesafe/jev-next"

      HTTPTest.json(%{
        "model" => "typesafe/jev-next",
        "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.4}},
        "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
      })
    end)

    for model <- [inline_model, ReqLLM.model!(inline_model)] do
      assert {:ok, result} =
               ReqLLM.evaluate(model, "text", %{urgent: @questions.urgent},
                 api_key: "openrouter-test-key",
                 http_options: [adapter: {HTTPTest, __MODULE__.OpenRouterInline}]
               )

      assert result.object["urgent"]["probability"] == 0.4
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: unknown}} =
             ReqLLM.evaluate(
               %{provider: :openrouter, id: "typesafe/jev-next"},
               "text",
               @questions,
               http_options: [adapter: fn _req -> flunk("unexpected HTTP request") end]
             )

    assert unknown =~ "Unknown evaluation model spec"
  end

  test "returns a response error for malformed OpenRouter Decisions data" do
    HTTPTest.stub(__MODULE__.OpenRouterMalformed, fn req ->
      assert Request.build_uri(req).path == "/api/alpha/decisions"
      HTTPTest.json(%{"answers" => %{}})
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 200}} =
             ReqLLM.evaluate("openrouter:typesafe/jev-1.13", "text", @questions,
               api_key: "openrouter-test-key",
               http_options: [adapter: {HTTPTest, __MODULE__.OpenRouterMalformed}]
             )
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
               http_options: [adapter: {HTTPTest, __MODULE__.Success}],
               fixture: {:typesafe, "basic"},
               telemetry: %{test: true}
             )

    assert opts[:total_timeout] == :infinity
    assert opts[:provider_options] == [openrouter_provider: %{zdr: true}]
    assert opts[:http_options] == [adapter: {HTTPTest, __MODULE__.Success}]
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
      [http_options: [1]],
      [http_options: [{"adapter", :invalid}]],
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
               http_options: [adapter: fn _req -> flunk("unexpected HTTP request") end]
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

    no_http = [adapter: fn _req -> flunk("unexpected HTTP request") end]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.generate_text("typesafe:jev-latest", "hello",
               api_key: "test-key",
               http_options: no_http
             )

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.generate_object(
               "typesafe:jev-latest",
               "hello",
               [answer: [type: :string, required: true]],
               api_key: "test-key",
               http_options: no_http
             )

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, {:http_streaming_failed, {:provider_build_failed, error}}} =
               ReqLLM.stream_text("typesafe:jev-latest", "hello", api_key: "test-key")

      assert %ReqLLM.Error.Invalid.Parameter{} = error
    end)
  end

  test "returns a response error for malformed provider data" do
    HTTPTest.stub(__MODULE__.Malformed, fn _req ->
      HTTPTest.json(%{"answers" => %{}})
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 200}} =
             ReqLLM.evaluate("typesafe:jev-latest", "text", @questions,
               api_key: "test-key",
               http_options: [adapter: {HTTPTest, __MODULE__.Malformed}]
             )
  end

  defp decode_body(req) do
    req.body |> IO.iodata_to_binary() |> Jason.decode!()
  end

  defp base_catalog_model?(provider, id) do
    if function_exported?(LLMDB, :model, 3) do
      match?(
        {:ok, _},
        Function.capture(LLMDB, :model, 3).(provider, id, match: :exact, catalog: :base)
      )
    else
      %{base_models: models} = Function.capture(LLMDB.Catalog, :snapshot, 0).()
      Enum.any?(models, &(&1.provider == provider and &1.id == id))
    end
  end

  test "malformed state and unsupported catalog models fail before dispatch" do
    opts = [api_key: "demo", http_options: [adapter: fn _ -> flunk("unexpected dispatch") end]]

    for model <- [
          {:cohere, "rerank-v3.5"},
          {:cohere, "rerank-v3.5", []},
          %{provider: :cohere, id: "rerank-v3.5"},
          {:openai, "missing-test-model"},
          "absent_provider:missing"
        ] do
      assert {:error, reason} = ReqLLM.evaluate(model, "state", @questions, opts)
      assert is_exception(reason)
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.evaluate("typesafe:jev-latest", "state", @questions, %{})

    for {state, questions} <- [{%{invalid: self()}, @questions}, {"state", %{bad: nil}}] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               ReqLLM.evaluate("typesafe:jev-latest", state, questions, opts)
    end

    assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
      ReqLLM.evaluate!("typesafe:jev-latest", "state", %{}, opts)
    end
  end
end

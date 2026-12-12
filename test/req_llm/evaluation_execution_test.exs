defmodule ReqLLM.EvaluationExecutionTest do
  use ExUnit.Case, async: false

  alias LLMDB.Model
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Providers.CatalogGateway
  alias ReqLLM.Test.CatalogFixture

  defmodule CustomProvider do
    use ReqLLM.Provider, id: :albert, default_base_url: "https://wrong.example"

    @impl ReqLLM.Provider
    def evaluation_protocols, do: ["openrouter_decisions"]

    def prepare_request(:evaluate, model, input, opts) do
      CatalogGateway.prepare_request(:evaluate, model, input, opts)
    end
  end

  defmodule GenericProvider do
    use ReqLLM.Provider, id: :cloudflare_workers_ai, default_base_url: "https://wrong.example"

    def prepare_request(_, _, _, _), do: raise("generic preparation must not imply support")
  end

  @questions %{
    route: %{type: :choice, choices: ["billing", "support"]},
    score: %{type: :score, min: 0, max: 2},
    urgent: %{type: :boolean}
  }

  setup_all do
    ReqLLM.Providers.register!(CustomProvider)
    ReqLLM.Providers.register!(GenericProvider)

    on_exit(fn ->
      ReqLLM.Providers.unregister(:albert)
      ReqLLM.Providers.unregister(:cloudflare_workers_ai)
    end)

    rejected =
      Enum.map(rejected_contracts(), fn {id, execution} ->
        %{model(:albert, id) | execution: execution}
      end)

    configured = %{
      model(:llmapi, "configured-evaluator")
      | base_url: nil,
        execution: %{
          evaluate: %{
            supported: true,
            family: "openrouter_decisions",
            wire_protocol: "openrouter_decisions",
            transport: "http",
            path: "/v1/decisions",
            provider_model_id: "wire-evaluator"
          }
        }
    }

    fixtures = Enum.map([:albert, :cloudflare_workers_ai, :llmapi], &model/1)
    CatalogFixture.install!(:req_llm_evaluation_fixtures, [configured | fixtures ++ rejected])
  end

  test "loads an executable evaluation offer and uses the provider runtime" do
    assert {:ok, provider} = LLMDB.provider(:llmapi)
    assert provider.catalog_only == false
    assert provider.runtime.base_url == "https://api.llmapi.ai/v1"
    assert provider.runtime.auth.type == "bearer"
    assert "llmapi:configured-evaluator" in ReqLLM.evaluation_models()

    HTTPTest.stub(__MODULE__, fn req ->
      uri = Request.build_uri(req)
      assert uri.host == "api.llmapi.ai"
      assert uri.path == "/v1/decisions"
      assert Request.get_header(req, "authorization") == "Bearer configured-key"
      HTTPTest.json(response())
    end)

    assert {:ok, result} =
             ReqLLM.evaluate("llmapi:configured-evaluator", "refund", @questions,
               api_key: "configured-key",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert result.model == "wire-evaluator"
    assert result.provider_meta.provider == :llmapi
  end

  for provider <- [:albert, :llmapi] do
    test "public evaluate reaches #{provider} with its contract and identity" do
      provider = unquote(provider)

      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        body = decode_body(req)
        assert uri.host == "gateway.example"
        assert uri.path == "/v1/custom/decide"
        assert Request.get_header(req, "authorization") == "Bearer gateway-key"
        assert body["model"] == "wire-evaluator"
        assert body["state"] == "refund"
        assert body["questions"]["urgent"]["type"] == "noul"
        HTTPTest.json(response())
      end)

      assert {:ok, result} =
               ReqLLM.evaluate("#{provider}:evaluator", "refund", @questions,
                 api_key: "gateway-key",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert result.model == "wire-evaluator"
      assert result.provider_meta.provider == provider
      assert result.object["route"]["probabilities"] == %{"billing" => 0.8, "support" => 0.2}
      assert result.object["score"]["score"] == 1.25
      assert result.object["urgent"]["probability"] == 0.7
      assert result.usage.input_tokens == 8
      assert result.usage.output_tokens == 3
    end
  end

  test "discovery uses the same explicit adapter and contract checks" do
    models = ReqLLM.evaluation_models()
    assert "albert:evaluator" in models
    assert "llmapi:evaluator" in models
    refute "cloudflare_workers_ai:evaluator" in models

    assert {:error, error} =
             ReqLLM.evaluate("cloudflare_workers_ai:evaluator", "refund", @questions, no_http())

    assert Exception.message(error) =~ "No evaluation adapter"
  end

  test "inline maps retain endpoint overrides and do not double the v1 prefix" do
    spec = model(:llmapi, "inline") |> Map.from_struct()

    HTTPTest.stub(__MODULE__, fn req ->
      uri = Request.build_uri(req)
      assert uri.host == "override.example"
      assert uri.path == "/v1/custom/decide"
      HTTPTest.json(response())
    end)

    assert {:ok, _} =
             ReqLLM.evaluate(spec, "refund", @questions,
               api_key: "key",
               base_url: "https://override.example/v1/",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )
  end

  test "rejects absent, disabled, incompatible and non-HTTP contracts before transport" do
    spec = model(:llmapi, "inline")

    invalid = [
      %{spec | capabilities: %{evaluate: false}},
      %{spec | execution: %{}},
      put_in(spec.execution.evaluate.supported, false),
      put_in(spec.execution.evaluate.family, "unknown_decisions"),
      put_in(spec.execution.evaluate.wire_protocol, "openai_decisions"),
      put_in(spec.execution.evaluate[:transport], "websocket"),
      put_in(spec.execution.evaluate.path, "//other.example/decisions")
    ]

    for model <- invalid do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               ReqLLM.evaluate(model, "refund", @questions, no_http())
    end
  end

  test "registered adapters reject protocols they did not declare instead of falling back" do
    spec = model(:albert, "inline") |> with_protocol("openai_decisions")

    assert {:error, error} = ReqLLM.evaluate(spec, "text", @questions, no_http())
    assert Exception.message(error) =~ "registered provider does not implement this protocol"
    refute ReqLLM.ProviderDispatch.executable?(spec, :evaluate)
  end

  test "catalog execution uses canonical metadata for an installed offer" do
    canonical = ReqLLM.model!("llmapi:evaluator")
    spoofed = %{canonical | execution: %{}, provider_model_id: "spoofed"}

    HTTPTest.stub(__MODULE__, fn req ->
      assert decode_body(req)["model"] == "wire-evaluator"
      assert Request.build_uri(req).path == "/v1/custom/decide"
      HTTPTest.json(response())
    end)

    assert {:ok, _} =
             ReqLLM.evaluate(spoofed, "text", @questions,
               api_key: "fixture-key",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    unsupported = model(:cloudflare_workers_ai) |> Map.put(:provider_model_id, "spoofed")
    assert {:error, error} = ReqLLM.evaluate(unsupported, "text", @questions, no_http())
    assert Exception.message(error) =~ "No evaluation adapter"
  end

  test "requires executable gateway runtime and supported authentication" do
    for {provider, message} <- [
          {:anthropic, "only bearer authentication is supported"},
          {:google_vertex, "the provider needs executable LLMDB runtime metadata"}
        ] do
      spec = model(provider, "unlisted-evaluation-fixture")
      assert {:error, error} = CatalogGateway.contract(spec, :evaluate, [])
      assert Exception.message(error) =~ message
    end
  end

  test "uses the gateway's configured credential rather than the protocol provider's key" do
    ReqLLM.Test.Env.isolate!(["LLM_API_KEY", "OPENROUTER_API_KEY"])
    System.put_env("LLM_API_KEY", "own-env-key")
    System.put_env("OPENROUTER_API_KEY", "wrong-key")

    HTTPTest.stub(__MODULE__, fn req ->
      assert Request.get_header(req, "authorization") == "Bearer own-env-key"
      HTTPTest.json(response())
    end)

    assert {:ok, _} =
             ReqLLM.evaluate("llmapi:evaluator", "text", @questions,
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )
  end

  test "joins root, versioned and custom prefixes and honors path overrides" do
    for {base_url, path, expected} <- [
          {"https://override.example", "/v1/decisions", "/v1/decisions"},
          {"https://override.example/v1/", "/v1/decisions", "/v1/decisions"},
          {"https://override.example/v1", "/decisions", "/v1/decisions"},
          {"https://override.example/proxy", "/v1/decisions", "/proxy/v1/decisions"},
          {"https://override.example/proxy/v1", "/v1/decisions", "/proxy/v1/decisions"},
          {"https://override.example/proxy/v1", "/proxy/v1/decisions", "/proxy/v1/decisions"}
        ] do
      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert uri.host == "override.example"
        assert uri.path == expected
        HTTPTest.json(response())
      end)

      assert {:ok, _} =
               ReqLLM.evaluate("llmapi:evaluator", "text", @questions,
                 api_key: "key",
                 base_url: base_url,
                 evaluate_path: path,
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )
    end
  end

  test "supports the System One protocol without a TypeSafe provider identity" do
    spec = model(:llmapi, "inline") |> with_protocol("typesafe_systemone")

    HTTPTest.stub(__MODULE__, fn req ->
      body = decode_body(req)
      assert body["state"] == %{"ticket" => "refund"}
      assert body["questions"]["urgent"]["type"] == "noul"
      HTTPTest.json(response())
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(spec, %{ticket: "refund"}, @questions,
               api_key: "key",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert result.provider_meta.provider == :llmapi
    assert result.object["score"]["score"] == 1.25

    assert {:error, error} =
             ReqLLM.evaluate(spec, ReqLLM.Context.new("text"), @questions, no_http())

    assert Exception.message(error) =~ "requires OpenAI Decisions"
  end

  test "OpenAI Decisions gateways compile images and retain answer distributions and identity" do
    spec = model(:llmapi, "inline") |> with_protocol("openai_decisions")

    questions = %{
      score: %{type: :score, instructions: "Severity?", criteria: ["low", "medium", "high"]}
    }

    context =
      ReqLLM.Context.new([
        ReqLLM.Context.user([
          ReqLLM.Message.ContentPart.text("Assess this"),
          ReqLLM.Message.ContentPart.image(<<1, 2, 3>>, "image/png")
        ])
      ])

    probabilities = [
      %{"label" => "low", "value" => 0, "probability" => 0.1},
      %{"label" => "medium", "value" => 1, "probability" => 0.55},
      %{"label" => "high", "value" => 2, "probability" => 0.35}
    ]

    HTTPTest.stub(__MODULE__, fn req ->
      body = decode_body(req)
      assert Request.build_uri(req).host == "gateway.example"
      assert body["model"] == "wire-evaluator"
      assert body["safety_identifier"] == "gateway-user"
      assert [%{"role" => "user", "content" => [_, image]}] = body["input"]
      assert image == %{"type" => "input_image", "image_url" => "data:image/png;base64,AQID"}
      assert [%{"name" => "score", "type" => "score"}] = body["questions"]

      HTTPTest.json(%{
        "model" => "wire-evaluator",
        "answers" => [
          %{
            "name" => "score",
            "type" => "score",
            "score" => 1.25,
            "confidence" => 0.55,
            "probabilities" => probabilities
          }
        ],
        "usage" => %{"input_tokens" => 8, "output_tokens" => 3}
      })
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(spec, context, questions,
               api_key: "key",
               provider_options: [safety_identifier: "gateway-user"],
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert result.provider_meta.provider == :llmapi
    assert result.provider_meta["api_type"] == "decisions"
    assert result.object["score"]["score"] == 1.25
    assert result.object["score"]["probabilities"] == probabilities
  end

  test "OpenAI Decisions gateways validate the request's ordered answer contract" do
    spec = model(:llmapi, "inline") |> with_protocol("openai_decisions")
    questions = %{urgent: %{type: :boolean, instructions: "Urgent?"}}

    HTTPTest.stub(__MODULE__, fn _req ->
      HTTPTest.json(%{
        "model" => "wire-evaluator",
        "answers" => [%{"name" => "wrong-name", "type" => "predicate", "probability" => 0.7}],
        "usage" => %{}
      })
    end)

    assert {:error, %ReqLLM.Error.API.Request{cause: %ReqLLM.Error.API.Response{}}} =
             ReqLLM.evaluate(spec, "text", questions,
               api_key: "key",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )
  end

  test "gateway requests retain retries and total timeout enforcement" do
    {:ok, attempts} = Agent.start_link(fn -> 0 end)

    HTTPTest.stub(__MODULE__, fn _req ->
      case Agent.get_and_update(attempts, &{&1, &1 + 1}) do
        0 ->
          HTTPTest.json(503, %{"error" => "busy"}, [{"retry-after", "0"}])

        _ ->
          HTTPTest.json(response())
      end
    end)

    assert {:ok, _} =
             ReqLLM.evaluate("llmapi:evaluator", "text", @questions,
               api_key: "key",
               max_retries: 1,
               total_timeout: 5_000,
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert Agent.get(attempts, & &1) == 2

    assert {:error, %ReqLLM.Error.API.Timeout{kind: :total}} =
             ReqLLM.evaluate("llmapi:evaluator", "text", @questions,
               api_key: "key",
               total_timeout: 20,
               http_options: [adapter: fn _req -> Process.sleep(:infinity) end]
             )
  end

  test "Google Decisions gateways retain bearer credentials and gateway identity" do
    spec = model(:llmapi, "google-evaluator") |> with_protocol("google_decisions")
    questions = %{urgent: %{type: :boolean, instructions: "Urgent?"}}
    context = ReqLLM.Context.new([ReqLLM.Context.user("Refund me")])

    HTTPTest.stub(__MODULE__, fn req ->
      uri = Request.build_uri(req)
      body = decode_body(req)
      assert uri.host == "gateway.example"
      assert uri.path == "/v1/custom/decide"
      assert Request.get_header(req, "authorization") == "Bearer gateway-key"
      assert Request.get_header(req, "x-goog-api-key") == nil
      assert body["model"] == "wire-evaluator"
      assert body["input"] == [%{"type" => "text", "text" => "Refund me"}]
      assert body["questions"]["urgent"]["type"] == "noul"

      HTTPTest.json(%{
        "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.7, "confidence" => 0.7}},
        "usage" => %{"total_input_tokens" => 8, "total_output_tokens" => 0, "total_tokens" => 8}
      })
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(spec, context, questions,
               api_key: "gateway-key",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )

    assert result.provider_meta.provider == :llmapi
    assert result.model == "wire-evaluator"
    assert result.object["urgent"]["probability"] == 0.7
    assert result.usage.input_tokens == 8
    assert result.usage.output_tokens == 0
  end

  test "gateway errors and malformed success bodies retain response errors" do
    for {status, body} <- [{401, %{"error" => "unauthorized"}}, {200, %{"answers" => %{}}}] do
      HTTPTest.stub(__MODULE__, fn _req ->
        HTTPTest.json(status, body)
      end)

      assert {:error, error} =
               ReqLLM.evaluate("llmapi:evaluator", "text", @questions,
                 api_key: "key",
                 max_retries: 0,
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert error.status == status
      assert error.response_body == body
    end
  end

  test "built-in adapters honor inline execution endpoints and wire models" do
    for {provider, protocol} <- [
          {:typesafe, "typesafe_systemone"},
          {:openrouter, "openrouter_decisions"},
          {:openai, "openai_decisions"}
        ] do
      spec = model(provider, "inline") |> with_protocol(protocol)
      questions = %{urgent: %{type: :boolean, instructions: "Urgent?"}}

      HTTPTest.stub(__MODULE__, fn req ->
        uri = Request.build_uri(req)
        assert uri.host == "gateway.example"
        assert uri.path == "/v1/custom/decide"
        assert decode_body(req)["model"] == "wire-evaluator"
        assert Request.get_header(req, "authorization") == "Bearer own-key"

        answers =
          if provider == :openai,
            do: [%{"name" => "urgent", "type" => "predicate", "probability" => 0.7}],
            else: %{"urgent" => %{"type" => "noul", "noul" => 0.7}}

        HTTPTest.json(%{"model" => "wire-evaluator", "answers" => answers, "usage" => %{}})
      end)

      assert {:ok, result} =
               ReqLLM.evaluate(spec, "text", questions,
                 api_key: "own-key",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert result.provider_meta.provider == provider

      assert {:ok, _} =
               ReqLLM.evaluate(spec, "text", questions,
                 api_key: "own-key",
                 base_url: "https://gateway.example/v1/",
                 evaluate_path: "/custom/decide",
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )
    end
  end

  test "discovery excludes missing and unsupported contracts even on a registered evaluator" do
    for {id, _execution} <- rejected_contracts() do
      spec = "albert:" <> id
      refute spec in ReqLLM.evaluation_models()
      assert {:error, error} = ReqLLM.evaluate(spec, "text", @questions, no_http())
      assert Exception.message(error) =~ "evaluation"
    end
  end

  defp rejected_contracts do
    [
      {"missing-evaluation-contract", %{}},
      {"disabled-evaluation-contract", %{evaluate: %{supported: false}}},
      {"incompatible-evaluation-contract",
       %{
         evaluate: %{
           supported: true,
           family: "custom_decisions",
           wire_protocol: "custom_decisions"
         }
       }}
    ]
  end

  defp with_protocol(model, protocol) do
    update_in(model.execution.evaluate, fn execution ->
      %{execution | family: protocol, wire_protocol: protocol}
    end)
  end

  defp model(provider, id \\ "evaluator") do
    %Model{
      provider: provider,
      id: id,
      model: id,
      provider_model_id: "wrong-model",
      base_url: "https://wrong-model.example",
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: "openrouter_decisions",
          wire_protocol: "openrouter_decisions",
          base_url: "https://gateway.example/v1",
          path: "/v1/custom/decide",
          provider_model_id: "wire-evaluator"
        }
      },
      catalog_only: false
    }
  end

  defp response do
    %{
      "model" => "wire-evaluator",
      "answers" => %{
        "route" => %{
          "type" => "choice",
          "choice" => "billing",
          "probabilities" => %{"billing" => 0.8, "support" => 0.2}
        },
        "score" => %{"type" => "score", "score" => 1.25},
        "urgent" => %{"type" => "noul", "noul" => 0.7}
      },
      "usage" => %{"input_tokens" => 8, "output_tokens" => 3}
    }
  end

  defp no_http do
    [http_options: [adapter: fn _req -> flunk("unexpected HTTP request") end]]
  end

  defp decode_body(req) do
    req.body |> IO.iodata_to_binary() |> Jason.decode!()
  end
end

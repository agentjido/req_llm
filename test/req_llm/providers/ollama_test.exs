defmodule ReqLLM.Providers.OllamaTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers.Ollama

  @nimble_fixture Path.join(__DIR__, "fixtures/ollama/nimble-systemone.json")

  test "evaluates a local decision model without sending an authorization header" do
    model = %{
      provider: :ollama,
      id: "nimble:latest",
      capabilities: %{chat: false, evaluate: true},
      execution: %{
        evaluate: %{
          supported: true,
          family: "typesafe_systemone",
          wire_protocol: "typesafe_systemone",
          path: "/v1/systemone",
          provider_model_id: "nimble:latest"
        }
      }
    }

    state = "The customer requests a refund for a duplicate charge."

    questions = %{
      route: %{
        type: :choice,
        criteria: %{"z_billing" => "Billing and refunds", "a_other" => "Other"},
        instructions: "Which department handles this?"
      },
      refund: %{type: :boolean, instructions: "Is the customer requesting a refund?"},
      urgency: %{
        type: :score,
        instructions: "How urgent is this request?",
        criteria: ["Routine", "Soon", "Immediate"]
      }
    }

    body = @nimble_fixture |> File.read!() |> Jason.decode!()

    Req.Test.stub(__MODULE__.Nimble, fn conn ->
      assert conn.request_path == "/proxy/v1/systemone"
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      assert conn.body_params["model"] == "nimble:latest"
      assert conn.body_params["state"] == state
      assert conn.body_params["questions"]["refund"]["type"] == "noul"

      assert conn.body_params["questions"]["urgency"]["criteria"] == [
               "Routine",
               "Soon",
               "Immediate"
             ]

      Req.Test.json(conn, body)
    end)

    assert {:ok, response} =
             ReqLLM.evaluate(model, state, questions,
               base_url: "http://localhost:11434/proxy/v1",
               req_http_options: [plug: {Req.Test, __MODULE__.Nimble}]
             )

    assert response.object["refund"] == %{
             "type" => "boolean",
             "probability" => body["answers"]["refund"]["noul"]
           }

    assert response.object["route"]["choice"] == "z_billing"
    assert response.object["urgency"] == body["answers"]["urgency"]
    assert response.usage.input_tokens == body["usage"]["input_tokens"]

    assert response.provider_meta == %{
             provider: :ollama,
             operation: :evaluate,
             raw_response: body
           }
  end

  defp ollama_model do
    %LLMDB.Model{
      id: "qwen2.5-coder:14b",
      model: "qwen2.5-coder:14b",
      provider: :ollama,
      capabilities: %{chat: true, tools: %{enabled: true}},
      limits: %{context: 32_768, output: 4096}
    }
  end

  defp req_with_opts(opts) do
    %Req.Request{options: Map.new(opts)}
  end

  defp materialize_body_through_request_steps(%Req.Request{} = request) do
    skip = [:run_finch, :put_plug, :cache, :llm_telemetry_start]

    Enum.reduce(request.request_steps, request, fn {name, step}, acc ->
      if name in skip do
        acc
      else
        case step.(acc) do
          %Req.Request{} = req -> req
          {%Req.Request{} = req, _resp_or_err} -> req
        end
      end
    end)
  end

  defp simple_context do
    %ReqLLM.Context{
      messages: [
        %ReqLLM.Message{
          role: :user,
          content: [%ReqLLM.Message.ContentPart{type: :text, text: "hello"}]
        }
      ]
    }
  end

  describe "build_body/1" do
    test "omits :options key when no num_ctx given" do
      request = req_with_opts(model: "llama3", context: simple_context())
      body = Ollama.build_body(request)
      refute Map.has_key?(body, :options)
    end

    test "injects options.num_ctx when num_ctx is given" do
      request = req_with_opts(model: "llama3", context: simple_context(), num_ctx: 4096)
      body = Ollama.build_body(request)
      assert body.options == %{num_ctx: 4096}
    end

    test "injects keep_alive at body top-level when given" do
      request = req_with_opts(model: "llama3", context: simple_context(), keep_alive: "30m")
      body = Ollama.build_body(request)
      assert body.keep_alive == "30m"
    end

    test "omits :reasoning_effort key when not given" do
      request = req_with_opts(model: "llama3", context: simple_context())
      body = Ollama.build_body(request)
      refute Map.has_key?(body, :reasoning_effort)
    end

    test "injects reasoning_effort at body top-level, atom coerced to string (:none disables thinking)" do
      request =
        req_with_opts(model: "qwen3:14b", context: simple_context(), reasoning_effort: :none)

      body = Ollama.build_body(request)
      assert body.reasoning_effort == "none"
    end
  end

  describe "translate_options/3" do
    test "normalizes every Ollama-supported reasoning effort" do
      for effort <- [:none, :low, :medium, :high, :max] do
        assert {translated, []} =
                 Ollama.translate_options(:chat, ollama_model(), reasoning_effort: effort)

        assert translated[:reasoning_effort] == Atom.to_string(effort)
      end
    end

    test "omits the provider default reasoning effort" do
      assert {translated, []} =
               Ollama.translate_options(:chat, ollama_model(), reasoning_effort: :default)

      refute Keyword.has_key?(translated, :reasoning_effort)
    end

    test "clamps unsupported canonical levels to Ollama equivalents" do
      for {effort, expected} <- [minimal: "low", xhigh: "max"] do
        assert {translated, [warning]} =
                 Ollama.translate_options(:chat, ollama_model(), reasoning_effort: effort)

        assert translated[:reasoning_effort] == expected
        assert warning =~ "was clamped"
      end
    end

    test "drops unknown direct-callback values with a warning" do
      assert {translated, [warning]} =
               Ollama.translate_options(:chat, ollama_model(), reasoning_effort: :extreme)

      refute Keyword.has_key?(translated, :reasoning_effort)
      assert warning =~ "will be ignored"
    end
  end

  describe "attach/3" do
    test "sets no authorization header" do
      request = Req.new(url: "http://localhost:11434/v1/chat/completions")
      result = Ollama.attach(request, ollama_model(), [])
      refute Map.has_key?(result.headers, "authorization")
    end

    test "keeps standard response pipeline steps" do
      result = Ollama.attach(Req.new(), ollama_model(), [])

      request_steps = Keyword.keys(result.request_steps)
      response_steps = Keyword.keys(result.response_steps)

      assert :llm_encode_body in request_steps
      assert :llm_decode_response in response_steps
      assert :llm_usage in response_steps
      assert :llm_telemetry_stop in response_steps
      assert result.private[:req_llm_model].provider == :ollama
    end
  end

  describe "prepare_request/4" do
    test "embedding requests include dimensions in the body" do
      model = %{
        ollama_model()
        | id: "qwen3-embedding:0.6b",
          model: "qwen3-embedding:0.6b",
          capabilities: %{embeddings: true}
      }

      {:ok, request} =
        Ollama.prepare_request(:embedding, model, "Follow the white rabbit.", dimensions: 32)

      assert Ollama.build_body(request).dimensions == 32
    end

    test "object requests use Ollama json_schema response format" do
      {:ok, compiled_schema} =
        ReqLLM.Schema.compile(answer: [type: :string, required: true])

      {:ok, request} =
        Ollama.prepare_request(:object, ollama_model(), "Return ok",
          compiled_schema: compiled_schema
        )

      encoded = Ollama.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded)

      assert body["response_format"]["type"] == "json_schema"
      assert body["response_format"]["json_schema"]["name"] == "structured_output"

      assert body["response_format"]["json_schema"]["schema"]["properties"]["answer"]["type"] ==
               "string"

      refute Map.has_key?(body, "tools")
      refute Map.has_key?(body, "tool_choice")
    end

    test "object requests accept flat map and namespaced provider options" do
      {:ok, compiled_schema} = ReqLLM.Schema.compile(answer: [type: :string, required: true])

      for provider_options <- [
            %{num_ctx: 2048},
            [ollama: [num_ctx: 2048]],
            %{ollama: %{num_ctx: 2048}}
          ] do
        {:ok, request} =
          Ollama.prepare_request(:object, ollama_model(), "Return ok",
            compiled_schema: compiled_schema,
            provider_options: provider_options
          )

        body = ReqLLM.Test.Helpers.json_body(Ollama.encode_body(request))

        assert body["options"] == %{"num_ctx" => 2048}
        assert body["response_format"]["type"] == "json_schema"
        refute Map.has_key?(body["response_format"]["json_schema"], "strict")
      end
    end

    test "request processing translates reasoning effort before encoding" do
      {:ok, request} =
        Ollama.prepare_request(:chat, ollama_model(), "ping", reasoning_effort: :minimal)

      encoded = Ollama.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded)

      assert body["reasoning_effort"] == "low"
    end
  end

  describe "request body materialization" do
    test "llm_encode_body runs before Req's encode_body so the body is materialized" do
      {:ok, request} = Ollama.prepare_request(:chat, ollama_model(), "ping", [])

      step_keys = Keyword.keys(request.request_steps)

      assert Enum.find_index(step_keys, &(&1 == :llm_encode_body)) <
               Enum.find_index(step_keys, &(&1 == :encode_body)),
             "llm_encode_body must precede Req's encode_body, got: #{inspect(step_keys)}"
    end

    test "outgoing request carries a non-empty JSON body with model + messages" do
      {:ok, request} = Ollama.prepare_request(:chat, ollama_model(), "ping", [])

      materialized = materialize_body_through_request_steps(request)

      body = materialized.body
      assert is_binary(body) or is_list(body)
      body_string = IO.iodata_to_binary(body)
      refute body_string == "", "outgoing request body must not be empty"

      decoded = Jason.decode!(body_string)
      assert decoded["model"] == "qwen2.5-coder:14b"
      assert is_list(decoded["messages"])
      assert decoded["messages"] != []
    end
  end

  describe "attach_stream/4" do
    test "builds auth-free streaming request without Ollama API key" do
      original_key = System.get_env("OLLAMA_API_KEY")
      System.delete_env("OLLAMA_API_KEY")

      try do
        assert {:ok, request} =
                 Ollama.attach_stream(ollama_model(), simple_context(), [], ReqLLM.Finch)

        headers = Map.new(request.headers)

        assert request.method == "POST"
        assert request.scheme == :http
        assert request.host == "localhost"
        assert request.path == "/v1/chat/completions"
        assert headers["Accept"] == "text/event-stream"
        refute Map.has_key?(headers, "Authorization")
      after
        if original_key, do: System.put_env("OLLAMA_API_KEY", original_key)
      end
    end

    test "carries a non-empty JSON body with model + messages (regression: empty-body bug)" do
      assert {:ok, request} =
               Ollama.attach_stream(ollama_model(), simple_context(), [], ReqLLM.Finch)

      assert is_binary(request.body) or is_list(request.body)
      body_string = IO.iodata_to_binary(request.body)
      refute body_string == "", "streaming request body must not be empty"

      decoded = Jason.decode!(body_string)
      assert decoded["model"] == "qwen2.5-coder:14b"
      assert decoded["stream"] == true
      assert is_list(decoded["messages"])
      assert decoded["messages"] != []
    end

    test "translates reasoning effort in streaming request bodies" do
      assert {:ok, request} =
               Ollama.attach_stream(
                 ollama_model(),
                 simple_context(),
                 [reasoning_effort: :xhigh],
                 ReqLLM.Finch
               )

      decoded = request.body |> IO.iodata_to_binary() |> Jason.decode!()

      assert decoded["reasoning_effort"] == "max"
    end
  end
end

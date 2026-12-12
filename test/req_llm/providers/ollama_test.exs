defmodule ReqLLM.Providers.OllamaTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1, json_iodata: 1]

  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Providers.Ollama

  @nimble_fixture Path.join(__DIR__, "fixtures/ollama/nimble-systemone.json")

  test "unsupported requests report local evaluation alongside generation and embedding" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             Ollama.prepare_request(:speech, "unused", "unused", [])

    assert message ==
             "operation: :speech not supported by #{inspect(Ollama)}. Supported operations: [:chat, :object, :embedding, :evaluate]"
  end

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

    HTTPTest.stub(__MODULE__.Nimble, fn %Request{} = req ->
      assert Request.build_uri(req).path == "/proxy/v1/systemone"
      assert Request.get_header(req, "authorization") == nil
      decoded = Jason.decode!(IO.iodata_to_binary(req.body))
      assert decoded["model"] == "nimble:latest"
      assert decoded["state"] == state
      assert decoded["questions"]["refund"]["type"] == "noul"

      assert decoded["questions"]["urgency"]["criteria"] == [
               "Routine",
               "Soon",
               "Immediate"
             ]

      HTTPTest.json(body)
    end)

    assert {:ok, response} =
             ReqLLM.evaluate(model, state, questions,
               base_url: "http://localhost:11434/proxy/v1",
               http_options: [adapter: {HTTPTest, __MODULE__.Nimble}]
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

  defp ollama_model(id \\ "qwen2.5-coder:14b") do
    %LLMDB.Model{
      id: id,
      model: id,
      provider: :ollama,
      capabilities: %{chat: true, tools: %{enabled: true}},
      limits: %{context: 32_768, output: 4096}
    }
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

  describe "build_body/4" do
    test "omits :options key when no num_ctx given" do
      body = Ollama.build_body(:chat, ollama_model("llama3"), simple_context(), [])
      refute Map.has_key?(body, :options)
    end

    test "injects options.num_ctx when num_ctx is given" do
      body = Ollama.build_body(:chat, ollama_model("llama3"), simple_context(), num_ctx: 4096)
      assert body.options == %{num_ctx: 4096}
    end

    test "injects keep_alive at body top-level when given" do
      body =
        Ollama.build_body(:chat, ollama_model("llama3"), simple_context(), keep_alive: "30m")

      assert body.keep_alive == "30m"
    end

    test "omits :reasoning_effort key when not given" do
      body = Ollama.build_body(:chat, ollama_model("llama3"), simple_context(), [])
      refute Map.has_key?(body, :reasoning_effort)
    end

    test "injects reasoning_effort at body top-level, atom coerced to string" do
      body =
        Ollama.build_body(
          :chat,
          ollama_model("qwen3:14b"),
          simple_context(),
          reasoning_effort: :none
        )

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

  describe "auth-free request metadata" do
    test "sets no authorization header" do
      {:ok, request} = Ollama.prepare_request(:chat, ollama_model(), "ping", [])
      assert Request.get_header(request, "authorization") == nil
    end

    test "records standard provider metadata on the request" do
      {:ok, request} = Ollama.prepare_request(:chat, ollama_model(), "ping", [])

      assert %Request{method: :post, url: "/chat/completions"} = request
      assert request.private[:provider_mod] == Ollama
      assert request.private[:req_llm_model].provider == :ollama
      assert request.private[:operation] == :chat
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

      assert decoded_request_body(request)["dimensions"] == 32
    end

    test "object requests use Ollama json_schema response format" do
      {:ok, compiled_schema} =
        ReqLLM.Schema.compile(answer: [type: :string, required: true])

      {:ok, request} =
        Ollama.prepare_request(:object, ollama_model(), "Return ok",
          compiled_schema: compiled_schema
        )

      body = decoded_request_body(request)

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

        body = decoded_request_body(request)

        assert body["options"] == %{"num_ctx" => 2048}
        assert body["response_format"]["type"] == "json_schema"
        refute Map.has_key?(body["response_format"]["json_schema"], "strict")
      end
    end

    test "request processing translates reasoning effort before encoding" do
      {:ok, request} =
        Ollama.prepare_request(:chat, ollama_model(), "ping", reasoning_effort: :minimal)

      body = decoded_request_body(request)

      assert body["reasoning_effort"] == "low"
    end
  end

  describe "request body materialization" do
    test "prepare_request populates request.options[:json] directly" do
      {:ok, request} = Ollama.prepare_request(:chat, ollama_model(), "ping", [])

      assert is_map(request.options[:json])
      decoded = decoded_request_body(request)
      assert decoded["model"] == "qwen2.5-coder:14b"
      assert is_list(decoded["messages"])
      assert decoded["messages"] != []
    end

    test "outgoing request carries a non-empty JSON body with model + messages" do
      {:ok, request} = Ollama.prepare_request(:chat, ollama_model(), "ping", [])

      HTTPTest.stub(__MODULE__.BodyCheck, fn %Request{} = req ->
        assert is_binary(req.body) or is_list(req.body)
        body_string = IO.iodata_to_binary(req.body)
        refute body_string == "", "outgoing request body must not be empty"

        decoded = Jason.decode!(body_string)
        assert decoded["model"] == "qwen2.5-coder:14b"
        assert is_list(decoded["messages"])
        assert decoded["messages"] != []

        HTTPTest.json(%{"ok" => true})
      end)

      assert {:ok, _resp} =
               Client.request(request, adapter: {HTTPTest, __MODULE__.BodyCheck})
    end
  end

  describe "streaming requests" do
    test "builds auth-free streaming request without Ollama API key" do
      original_key = System.get_env("OLLAMA_API_KEY")
      System.delete_env("OLLAMA_API_KEY")

      try do
        assert {:ok, request} =
                 Ollama.prepare_request(:chat, ollama_model(), simple_context(), stream: true)

        uri = Request.build_uri(request)

        assert request.method == :post
        assert uri.scheme == "http"
        assert uri.host == "localhost"
        assert uri.path == "/v1/chat/completions"
        assert Request.get_header(request, "accept") == "text/event-stream"
        assert Request.get_header(request, "authorization") == nil
      after
        if original_key, do: System.put_env("OLLAMA_API_KEY", original_key)
      end
    end

    test "carries a non-empty JSON body with model + messages (regression: empty-body bug)" do
      assert {:ok, request} =
               Ollama.prepare_request(:chat, ollama_model(), simple_context(), stream: true)

      body_string = json_iodata(request)
      refute body_string == "", "streaming request body must not be empty"

      decoded = Jason.decode!(body_string)
      assert decoded["model"] == "qwen2.5-coder:14b"
      assert decoded["stream"] == true
      assert is_list(decoded["messages"])
      assert decoded["messages"] != []
    end

    test "translates reasoning effort in streaming request bodies" do
      assert {:ok, request} =
               Ollama.prepare_request(
                 :chat,
                 ollama_model(),
                 simple_context(),
                 stream: true,
                 reasoning_effort: :xhigh
               )

      decoded = decoded_request_body(request)

      assert decoded["reasoning_effort"] == "max"
    end
  end
end

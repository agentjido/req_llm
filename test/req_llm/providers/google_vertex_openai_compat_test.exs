defmodule ReqLLM.Providers.GoogleVertex.OpenAICompatTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.GoogleVertex
  alias ReqLLM.Providers.GoogleVertex.OpenAICompat

  defp context_fixture(user_message \\ "Hello, how are you?") do
    Context.new([
      Context.system("You are a helpful assistant."),
      Context.user(user_message)
    ])
  end

  describe "endpoint routing" do
    test "openai_compat model routes to endpoints/openapi/chat/completions" do
      model = ReqLLM.Test.ModelFixtures.vertex_openai("zai-org/glm-4.7-maas", "glm")
      context = context_fixture()

      opts = [
        access_token: "fake-token",
        project_id: "test-project",
        region: "us-central1"
      ]

      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)
      url = Request.build_url(request)

      assert url =~
               "endpoints/openapi/chat/completions"

      refute url =~ "publishers/"
      refute url =~ "rawPredict"
    end

    test "openai_compat streaming routes to endpoints/openapi/chat/completions" do
      model = ReqLLM.Test.ModelFixtures.vertex_openai("zai-org/glm-4.7-maas", "glm")
      context = context_fixture()

      opts = [
        access_token: "fake-token",
        project_id: "test-project",
        region: "us-central1",
        stream: true
      ]

      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)
      uri = Request.build_uri(request)

      assert uri.path =~ "endpoints/openapi/chat/completions"
      refute uri.path =~ "publishers/"
      refute uri.path =~ "streamRawPredict"
      assert Request.get_header(request, "accept") == "text/event-stream"
    end

    test "openai_compat model includes project and region in path" do
      model = ReqLLM.Test.ModelFixtures.vertex_openai("zai-org/glm-4.7-maas", "glm")
      context = context_fixture()

      opts = [
        access_token: "fake-token",
        project_id: "my-project",
        region: "europe-west1"
      ]

      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)
      url = Request.build_url(request)

      assert url =~ "projects/my-project"
      assert url =~ "locations/europe-west1"
    end
  end

  describe "provider_options validation" do
    test "response_format is accepted and included in request body for openai_compat models" do
      model = ReqLLM.Test.ModelFixtures.vertex_openai("zai-org/glm-4.7-maas", "glm")
      context = context_fixture()

      opts = [
        access_token: "fake-token",
        project_id: "test-project",
        region: "us-central1",
        provider_options: [response_format: %{type: "json_object"}]
      ]

      assert {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)

      body = request.options[:json]
      assert body[:response_format] == %{type: "json_object"}
    end

    test "response_format is warned and stripped for Claude models" do
      {:ok, model} = ReqLLM.model("google_vertex:claude-haiku-4-5@20251001")
      context = context_fixture()

      opts = [
        access_token: "fake-token",
        project_id: "test-project",
        region: "us-central1",
        provider_options: [response_format: %{type: "json_object"}]
      ]

      assert ExUnit.CaptureLog.capture_log(fn ->
               {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)

               body = request.options[:json]
               refute Map.has_key?(body, :response_format)
             end) =~ "response_format is not supported for Claude models on Vertex AI"
    end

    test "response_format is warned and stripped for Gemini models" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-flash")
      context = context_fixture()

      opts = [
        access_token: "fake-token",
        project_id: "test-project",
        region: "us-central1",
        provider_options: [response_format: %{type: "json_object"}]
      ]

      assert ExUnit.CaptureLog.capture_log(fn ->
               {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)

               body = request.options[:json]
               refute Map.has_key?(body, :response_format)
             end) =~ "response_format is not supported for Gemini models on Vertex AI"
    end
  end

  describe "credentials in provider_options" do
    test "accepts credentials inside provider_options for chat" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      context = context_fixture()

      opts = [
        provider_options: [
          access_token: "fake-token",
          project_id: "test-project",
          region: "us-central1"
        ]
      ]

      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)
      url = Request.build_url(request)

      assert url =~ "us-central1-aiplatform.googleapis.com"
      assert url =~ "projects/test-project"
    end

    test "top-level credentials take precedence over provider_options for chat" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-pro")
      context = context_fixture()

      opts = [
        access_token: "top-token",
        project_id: "top-project",
        region: "eu-west4",
        provider_options: [
          access_token: "nested-token",
          project_id: "nested-project",
          region: "us-central1"
        ]
      ]

      {:ok, request} = GoogleVertex.prepare_request(:chat, model, context, opts)
      url = Request.build_url(request)

      assert url =~ "eu-west4-aiplatform.googleapis.com"
      assert url =~ "projects/top-project"
    end
  end

  describe "model family resolution" do
    test "uses the family for custom IDs and gives a known ID priority" do
      for {family, protocol} <- [
            {"claude-opus", :anthropic_messages},
            {"mistral-small", :openai_chat},
            {"codestral", :openai_chat}
          ] do
        model = %LLMDB.Model{provider: :google_vertex, id: "custom", extra: %{family: family}}
        assert GoogleVertex.resolved_wire_protocol(model, :chat, []) == protocol

        assert GoogleVertex.resolved_wire_protocol(%{model | id: "gemini-2.5-pro"}, :chat, []) ==
                 :google_gemini
      end
    end

    test "GLM model resolves to openai_compat formatter via extra.family" do
      model = ReqLLM.Test.ModelFixtures.vertex_openai("zai-org/glm-4.7-maas", "glm")

      assert model.extra[:family] == "glm"

      body = %{"usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5}}
      assert {:ok, _} = GoogleVertex.extract_usage(body, model)
    end

    test "GPT-OSS model resolves to openai_compat formatter via extra.family" do
      model = ReqLLM.Test.ModelFixtures.vertex_openai("openai/gpt-oss-120b-maas", "gpt-oss")

      assert model.extra[:family] == "gpt-oss"

      body = %{"usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5}}
      assert {:ok, _} = GoogleVertex.extract_usage(body, model)
    end

    test "Claude model still resolves via prefix matching" do
      {:ok, model} = ReqLLM.model("google_vertex:claude-haiku-4-5@20251001")

      body = %{"usage" => %{"input_tokens" => 10, "output_tokens" => 5}}
      assert {:ok, _} = GoogleVertex.extract_usage(body, model)
    end

    test "Gemini model still resolves via prefix matching" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-flash")

      body = %{
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 5,
          "totalTokenCount" => 15
        }
      }

      assert {:ok, _} = GoogleVertex.extract_usage(body, model)
    end

    test "model with no extra.family raises ArgumentError" do
      model = LLMDB.Model.new!(%{id: "unknown-model", provider: :google_vertex})

      assert_raise ArgumentError, ~r/Unknown model family/, fn ->
        GoogleVertex.extract_usage(%{}, model)
      end
    end

    test "model with nil extra raises ArgumentError" do
      model = LLMDB.Model.new!(%{id: "unknown-model", provider: :google_vertex, extra: nil})

      assert_raise ArgumentError, ~r/Unknown model family/, fn ->
        GoogleVertex.extract_usage(%{}, model)
      end
    end
  end

  describe "format_request/3" do
    test "produces OpenAI Chat Completions format" do
      context = context_fixture()
      opts = [max_tokens: 1024]

      body = OpenAICompat.format_request("zai-org/glm-4.7-maas", context, opts)

      assert body[:model] == "zai-org/glm-4.7-maas"
      assert is_list(body[:messages])
      assert length(body[:messages]) >= 2

      system_msg = Enum.find(body[:messages], &(&1[:role] == "system"))
      assert system_msg[:content] =~ "helpful assistant"

      user_msg = Enum.find(body[:messages], &(&1[:role] == "user"))
      assert user_msg != nil
    end

    test "includes temperature and max_tokens when provided" do
      context = context_fixture()
      opts = [temperature: 0.7, max_tokens: 2048]

      body = OpenAICompat.format_request("zai-org/glm-4.7-maas", context, opts)

      assert body[:temperature] == 0.7
      assert body[:max_tokens] == 2048
    end

    test "includes stream flag when set" do
      context = context_fixture()
      opts = [stream: true]

      body = OpenAICompat.format_request("zai-org/glm-4.7-maas", context, opts)

      assert body[:stream] == true
    end

    test "works with different model IDs" do
      context = context_fixture()
      opts = []

      body = OpenAICompat.format_request("openai/gpt-oss-120b-maas", context, opts)

      assert body[:model] == "openai/gpt-oss-120b-maas"
      assert is_list(body[:messages])
    end

    test "includes response_format when provided via provider_options" do
      context = context_fixture()
      opts = [provider_options: [response_format: %{type: "json_object"}]]

      body = OpenAICompat.format_request("zai-org/glm-4.7-maas", context, opts)

      assert body[:response_format] == %{type: "json_object"}
    end

    test "translates ReqLLM tool_choice to OpenAI function format" do
      context = context_fixture("What's the weather?")

      tool =
        ReqLLM.Tool.new!(
          name: "get_weather",
          description: "Get weather info",
          parameter_schema: [location: [type: :string, required: true]],
          callback: fn _ -> {:ok, %{}} end
        )

      opts = [
        tools: [tool],
        tool_choice: %{type: "tool", name: "get_weather"}
      ]

      body = OpenAICompat.format_request("zai-org/glm-4.7-maas", context, opts)

      assert body[:tool_choice] == %{
               type: "function",
               function: %{name: "get_weather"}
             }
    end

    test "injects structured_output tool for :object operation" do
      context = context_fixture("Extract the name")

      {:ok, schema} =
        ReqLLM.Schema.compile(name: [type: :string, required: true, doc: "The name"])

      opts = [operation: :object, compiled_schema: schema]

      body = OpenAICompat.format_request("zai-org/glm-4.7-maas", context, opts)

      assert is_list(body[:tools])

      tool_names =
        Enum.map(body[:tools], fn t ->
          get_in(t, [:function, :name]) || get_in(t, ["function", "name"])
        end)

      assert "structured_output" in tool_names

      assert body[:tool_choice] == %{type: "function", function: %{name: "structured_output"}}
    end
  end

  describe "parse_response/3 error handling" do
    test "converts Google Cloud error format to API.Request error" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{
        "error" => %{
          "code" => 429,
          "message" => "Resource exhausted: quota exceeded",
          "status" => "RESOURCE_EXHAUSTED"
        }
      }

      assert {:error, error} = OpenAICompat.parse_response(body, model, [])
      assert %ReqLLM.Error.API.Request{} = error
      assert error.status == 429
      assert error.reason == "Resource exhausted: quota exceeded"
      assert error.response_body == body
    end

    test "converts OpenAI-style error format to API.Request error" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{
        "error" => %{
          "message" => "Rate limit exceeded",
          "type" => "rate_limit_error"
        }
      }

      assert {:error, error} = OpenAICompat.parse_response(body, model, [])
      assert %ReqLLM.Error.API.Request{} = error
      assert error.status == nil
      assert error.reason == "Rate limit exceeded"
      assert error.response_body == body
    end

    test "converts simple string error to API.Request error" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{"error" => "Internal server error"}

      assert {:error, error} = OpenAICompat.parse_response(body, model, [])
      assert %ReqLLM.Error.API.Request{} = error
      assert error.reason == "Internal server error"
      assert error.response_body == body
    end

    test "handles unknown error structure gracefully" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{"error" => %{"details" => [%{"reason" => "something"}]}}

      assert {:error, error} = OpenAICompat.parse_response(body, model, [])
      assert %ReqLLM.Error.API.Request{} = error
      assert error.reason == "Unknown API error"
      assert error.response_body == body
    end
  end

  describe "parse_response/3" do
    test "parses standard OpenAI response format" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{
        "id" => "chatcmpl-123",
        "model" => "glm-4.7-maas",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => "Hello! I'm doing well, thank you for asking."
            },
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{
          "prompt_tokens" => 20,
          "completion_tokens" => 12,
          "total_tokens" => 32
        }
      }

      assert {:ok, response} = OpenAICompat.parse_response(body, model, [])
      assert response.message.role == :assistant

      text = ReqLLM.Response.text(response)
      assert text =~ "Hello!"
    end

    test "parses response with tool calls" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{
        "id" => "chatcmpl-456",
        "model" => "glm-4.7-maas",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "tool_calls" => [
                %{
                  "id" => "call_abc",
                  "type" => "function",
                  "function" => %{
                    "name" => "get_weather",
                    "arguments" => ~s({"location": "San Francisco"})
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{
          "prompt_tokens" => 30,
          "completion_tokens" => 15,
          "total_tokens" => 45
        }
      }

      assert {:ok, response} = OpenAICompat.parse_response(body, model, [])
      assert response.finish_reason == :tool_calls
    end

    test "merges with input context" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      input_context =
        Context.new([
          Context.system("You are helpful."),
          Context.user("Hi")
        ])

      body = %{
        "id" => "chatcmpl-789",
        "model" => "glm-4.7-maas",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => "Hello there!"
            },
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{
          "prompt_tokens" => 10,
          "completion_tokens" => 5,
          "total_tokens" => 15
        }
      }

      assert {:ok, response} = OpenAICompat.parse_response(body, model, context: input_context)
      assert length(response.context.messages) >= 2
    end
  end

  describe "extract_usage/2" do
    test "extracts usage from standard OpenAI format" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      body = %{
        "usage" => %{
          "prompt_tokens" => 100,
          "completion_tokens" => 50,
          "total_tokens" => 150
        }
      }

      assert {:ok, usage} = OpenAICompat.extract_usage(body, model)
      assert usage["prompt_tokens"] == 100
      assert usage["completion_tokens"] == 50
    end

    test "returns error when no usage field" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      assert {:error, _} = OpenAICompat.extract_usage(%{}, model)
    end
  end

  describe "decode_stream_event/2" do
    test "decodes content delta" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      event = %{
        data: %{
          "id" => "chatcmpl-stream",
          "choices" => [
            %{
              "index" => 0,
              "delta" => %{
                "content" => "Hello"
              }
            }
          ]
        }
      }

      chunks = OpenAICompat.decode_stream_event(event, model)
      assert is_list(chunks)
      assert chunks != []
    end

    test "handles terminal [DONE] event" do
      model = LLMDB.Model.new!(%{id: "zai-org/glm-4.7-maas", provider: :google_vertex})

      event = %{data: "[DONE]"}

      chunks = OpenAICompat.decode_stream_event(event, model)
      assert is_list(chunks)
      assert chunks != []
    end
  end
end

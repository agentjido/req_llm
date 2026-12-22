defmodule ReqLLM.Providers.OpenAITest do
  @moduledoc """
  Provider-level tests for OpenAI implementation.

  Tests the provider contract directly without going through Generation layer.
  Focus: prepare_request -> attach -> request -> decode pipeline.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenAI, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.OpenAI

  describe "body encoding & context translation" do
    test "encode_body for chat with tools but no tool_choice" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "test_tool",
          description: "A test tool",
          parameter_schema: [
            name: [type: :string, required: true, doc: "A name parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          tools: [tool]
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert is_list(decoded["tools"])
      assert length(decoded["tools"]) == 1
      refute Map.has_key?(decoded, "tool_choice")

      [encoded_tool] = decoded["tools"]
      assert encoded_tool["function"]["name"] == "test_tool"
    end

    test "encode_body for chat with tools and tool_choice" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      tool_choice = %{type: "function", function: %{name: "specific_tool"}}

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          tools: [tool],
          tool_choice: tool_choice
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "specific_tool"}
             }
    end

    test "encode_body for chat with tool_choice as string" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          tools: [tool],
          tool_choice: "required"
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == "required"
    end

    test "encode_body for chat with tool_choice as atom" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          tools: [tool],
          tool_choice: :required
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == "required"
    end

    test "encode_body preserves tool call IDs by default" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user("Add numbers"),
          ReqLLM.Context.assistant("",
            tool_calls: [
              %{id: "functions.add:0", name: "add", arguments: %{"a" => 1, "b" => 2}}
            ]
          ),
          ReqLLM.Context.tool_result("functions.add:0", "add", "3")
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)
      messages = decoded["messages"]

      assistant_message = Enum.find(messages, &(&1["role"] == "assistant"))
      tool_message = Enum.find(messages, &(&1["role"] == "tool"))

      assert get_in(assistant_message, ["tool_calls", Access.at(0), "id"]) == "functions.add:0"
      assert tool_message["tool_call_id"] == "functions.add:0"
    end

    test "encode_body round trips matched tool exchanges in assistant call order" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      base_context = Context.new([Context.user("Get weather and time")])

      assistant =
        Context.assistant("",
          tool_calls: [
            {"get_weather", %{city: "Paris"}, id: "call_1"},
            {"get_time", %{timezone: "Europe/Paris"}, id: "call_2"}
          ],
          metadata: %{provider_native: %{response_id: "resp_123"}}
        )

      results = [
        Context.tool_result("call_2", "get_time", "10:00 CEST"),
        Context.tool_result("call_1", "72°F and sunny")
      ]

      assert {:ok, context} = Context.append_tool_exchange(base_context, assistant, results)

      mock_request = %Req.Request{
        options: [context: context, model: model.model, stream: false]
      }

      decoded = mock_request |> OpenAI.encode_body() |> ReqLLM.Test.Helpers.json_body()
      assistant_message = Enum.find(decoded["messages"], &(&1["role"] == "assistant"))
      tool_messages = Enum.filter(decoded["messages"], &(&1["role"] == "tool"))

      assert Enum.map(assistant_message["tool_calls"], & &1["id"]) == ["call_1", "call_2"]
      assert Enum.map(tool_messages, & &1["tool_call_id"]) == ["call_1", "call_2"]
    end

    test "encode_body for o1 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model("openai:o1-mini")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          max_completion_tokens: 1000
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "o1-mini"
      assert decoded["max_completion_tokens"] == 1000
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "temperature")
    end

    test "encode_body for o3 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o3-mini"})
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          max_completion_tokens: 2000
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "o3-mini"
      assert decoded["max_completion_tokens"] == 2000
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "temperature")
    end

    test "encode_body for gpt-5 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          max_completion_tokens: 2500,
          temperature: 0.7
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "gpt-5"
      assert decoded["max_completion_tokens"] == 2500
      assert decoded["temperature"] == 0.7
      refute Map.has_key?(decoded, "max_tokens")
    end

    test "encode_body for o4 models uses max_completion_tokens" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o4-mini"})
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          max_completion_tokens: 3000
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "o4-mini"
      assert decoded["max_completion_tokens"] == 3000
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "temperature")
    end

    test "encode_body for regular models uses max_tokens" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          max_tokens: 1500,
          temperature: 0.7
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "gpt-4o"
      assert decoded["max_tokens"] == 1500
      assert decoded["temperature"] == 0.7
      refute Map.has_key?(decoded, "max_completion_tokens")
    end

    test "encode_body for embedding operation" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      text = "Hello, world!"

      mock_request = %Req.Request{
        options: [
          operation: :embedding,
          model: model.model,
          text: text,
          dimensions: 512
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "text-embedding-3-small"
      assert decoded["input"] == "Hello, world!"
      assert decoded["dimensions"] == 512
    end

    test "encode_body includes service_tier when provided" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          service_tier: "auto"
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["service_tier"] == "auto"
    end

    test "encode_body includes service_tier when provided as flex" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          service_tier: "flex"
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["service_tier"] == "flex"
    end

    test "encode_body includes verbosity when provided as atom" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          provider_options: [verbosity: :low]
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["verbosity"] == "low"
    end

    test "encode_body includes verbosity when provided as string" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          provider_options: [verbosity: "high"]
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["verbosity"] == "high"
    end

    test "encode_body omits verbosity when not provided" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      refute Map.has_key?(decoded, "verbosity")
    end
  end

  describe "response decoding" do
    test "decode_response for chat handles streaming responses" do
      # Create mock streaming chunks
      stream_chunks = [
        %{"choices" => [%{"delta" => %{"content" => "Hello"}}]},
        %{"choices" => [%{"delta" => %{"content" => " world"}}]},
        %{"choices" => [%{"finish_reason" => "stop"}]}
      ]

      # Create a mock stream for real-time streaming
      mock_real_time_stream = Stream.map(stream_chunks, & &1)

      # Create a mock Req response
      mock_resp = %Req.Response{
        status: 200,
        body: nil
      }

      # Create a mock request with context, model, and real-time stream
      context = context_fixture()
      model = "gpt-4o"

      mock_req = %Req.Request{
        options: [context: context, stream: true, model: model],
        private: %{real_time_stream: mock_real_time_stream}
      }

      # Test decode_response directly
      {req, resp} = OpenAI.decode_response({mock_req, mock_resp})

      assert req == mock_req
      assert %ReqLLM.Response{} = resp.body

      response = resp.body
      assert response.stream? == true
      assert is_struct(response.stream, Stream)
      assert response.model == model

      # Verify context is preserved (original messages only in streaming)
      assert length(response.context.messages) == 2

      # Verify stream structure and processing
      assert response.usage == %{
               input_tokens: 0,
               output_tokens: 0,
               total_tokens: 0,
               cached_tokens: 0,
               reasoning_tokens: 0
             }

      assert response.finish_reason == nil
      # http_task removed after fix for issue #42 (no duplicate request execution)
      # The OpenAI dispatcher stamps the API surface so the OTel bridge can
      # surface `openai.api.type` without URL-path spelunking.
      assert response.provider_meta == %{"api_type" => "chat_completions"}
    end

    test "decode_response for embedding returns raw body" do
      # Create a mock embedding response body
      mock_response_body = %{
        "object" => "list",
        "data" => [
          %{
            "object" => "embedding",
            "embedding" => [0.1, 0.2, 0.3],
            "index" => 0
          }
        ],
        "model" => "text-embedding-3-small",
        "usage" => %{
          "prompt_tokens" => 5,
          "total_tokens" => 5
        }
      }

      mock_resp = %Req.Response{
        status: 200,
        body: mock_response_body
      }

      mock_req = %Req.Request{
        options: [operation: :embedding, id: "text-embedding-3-small"]
      }

      # Test decode_response for embeddings
      {req, resp} = OpenAI.decode_response({mock_req, mock_resp})

      assert req == mock_req
      # For embeddings, body should be the raw parsed JSON
      assert resp.body == mock_response_body
    end
  end

  describe "option translation" do
    test "provider implements translate_options/3" do
      assert function_exported?(OpenAI, :translate_options, 3)
    end

    test "translate_options passes through normal options unchanged" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      # Test that normal translation returns options unchanged
      opts = [temperature: 0.7, max_tokens: 1000]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts == opts
      assert warnings == []
    end

    test "translate_options for o1 models renames max_tokens and drops sampling params" do
      {:ok, model} = ReqLLM.model("openai:o1-mini")

      opts = [max_tokens: 1000, temperature: 0.7, top_p: 0.9]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 1000
      refute Keyword.has_key?(translated_opts, :max_tokens)
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :top_p)
      assert length(warnings) == 3
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "sampling parameters"))
    end

    test "translate_options for o3 models renames max_tokens and drops temperature" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o3-mini"})

      opts = [max_tokens: 2000, temperature: 1.0, frequency_penalty: 0.1]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 2000
      assert translated_opts[:frequency_penalty] == 0.1
      refute Keyword.has_key?(translated_opts, :max_tokens)
      refute Keyword.has_key?(translated_opts, :temperature)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ ":temperature"))
    end

    test "translate_options for regular models passes through unchanged" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      opts = [max_tokens: 1000, temperature: 0.7, top_p: 0.9]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts == opts
      assert warnings == []
    end

    test "chat-latest uses completion tokens and omits sampling options for text and objects" do
      model = ReqLLM.model!("openai:chat-latest")
      opts = [max_tokens: 50, temperature: 0.7, top_p: 0.8]

      for operation <- [:chat, :object] do
        {translated, warnings} = OpenAI.translate_options(operation, model, opts)
        assert translated == [max_completion_tokens: 50]
        assert length(warnings) == 3
        assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
        assert Enum.any?(warnings, &(&1 =~ "temperature=1"))
        assert Enum.any?(warnings, &(&1 =~ ":top_p"))
      end
    end

    test "translate_options defaults audio output for gpt-audio chat models" do
      {:ok, model} = ReqLLM.model("openai:gpt-audio-mini")

      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, max_tokens: 1000)

      assert translated_opts[:modalities] == ["text", "audio"]
      assert translated_opts[:audio] == %{voice: "alloy", format: "mp3"}
      assert warnings == []
    end

    test "translate_options for gpt-5 models renames max_tokens and drops sampling params" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      opts = [max_tokens: 1500, temperature: 0.7, top_p: 0.9]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 1500
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :top_p)
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert length(warnings) == 3
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "sampling parameters"))
    end

    test "translate_options for gpt-5-mini models renames max_tokens and drops sampling params" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-mini")
      opts = [max_tokens: 2500, temperature: 0.5]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 2500
      refute Keyword.has_key?(translated_opts, :temperature)
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ "sampling parameters"))
    end

    test "translate_options for gpt-5-pro forces high reasoning effort" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-pro")
      opts = [max_tokens: 2500, reasoning_effort: :low]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 2500
      assert translated_opts[:reasoning_effort] == "high"
      refute Keyword.has_key?(translated_opts, :max_tokens)
      assert Enum.any?(warnings, &(&1 =~ "GPT-5 Pro only supports"))
    end

    test "translate_options for gpt-5-pro defaults reasoning effort to high" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-pro")
      opts = [max_tokens: 2500]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:reasoning_effort] == "high"
      assert Enum.any?(warnings, &(&1 =~ "Set :reasoning_effort to high"))
    end

    test "translate_options for o4 models renames max_tokens and drops temperature" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "o4-mini"})
      opts = [max_tokens: 3000, temperature: 0.8]
      {translated_opts, warnings} = OpenAI.translate_options(:chat, model, opts)

      assert translated_opts[:max_completion_tokens] == 3000
      refute Keyword.has_key?(translated_opts, :max_tokens)
      refute Keyword.has_key?(translated_opts, :temperature)
      assert length(warnings) == 2
      assert Enum.any?(warnings, &(&1 =~ "max_tokens"))
      assert Enum.any?(warnings, &(&1 =~ ":temperature"))
    end

    test "translate_options for non-chat operations passes through unchanged" do
      {:ok, model} = ReqLLM.model("openai:o1-mini")

      opts = [max_tokens: 1000, temperature: 0.7]
      {translated_opts, warnings} = OpenAI.translate_options(:embedding, model, opts)

      assert translated_opts == opts
      assert warnings == []
    end
  end

  describe "embedding support" do
    test "prepare_request for embedding with all options" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-large")
      text = "Sample text for embedding"
      opts = [dimensions: 1024, encoding_format: "float", user: "test-user"]

      {:ok, request} = OpenAI.prepare_request(:embedding, model, text, opts)

      assert request.options[:operation] == :embedding
      assert request.options[:text] == text
      assert request.options[:dimensions] == 1024
      assert request.options[:encoding_format] == "float"
      assert request.options[:user] == "test-user"
    end

    test "encode_body for embedding with optional parameters" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-large")

      mock_request = %Req.Request{
        options: [
          operation: :embedding,
          model: model.model,
          text: "Test embedding text",
          provider_options: [dimensions: 512, encoding_format: "base64"],
          user: "test-user-123"
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["model"] == "text-embedding-3-large"
      assert decoded["input"] == "Test embedding text"
      assert decoded["dimensions"] == 512
      assert decoded["encoding_format"] == "base64"
      assert decoded["user"] == "test-user-123"
    end
  end

  describe "error handling & robustness" do
    test "attach rejects invalid model provider" do
      {:ok, wrong_model} = ReqLLM.model("groq:llama-3.1-8b-instant")

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        Req.new() |> OpenAI.attach(wrong_model, [])
      end
    end
  end

  describe "OpenAI adapter classification" do
    test "classifies gpt-4.1 as Responses without reasoning defaults" do
      refute ReqLLM.Providers.OpenAI.AdapterHelpers.reasoning_model?("gpt-4.1-mini")
      assert ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?("gpt-4.1-mini")
    end

    test "classifies search-preview models as Chat Completions only" do
      alias ReqLLM.Providers.OpenAI.AdapterHelpers

      for id <- ["gpt-4o-search-preview", "gpt-4o-mini-search-preview"] do
        assert AdapterHelpers.search_preview_model?(id)
        refute AdapterHelpers.responses_model?(id)
      end

      refute AdapterHelpers.search_preview_model?("gpt-4o-mini")
      assert AdapterHelpers.responses_model?("gpt-4o-mini")
    end
  end

  describe "ResponsesAPI json_schema support" do
    test "ResponsesAPI omits encrypted reasoning include for non-reasoning models" do
      request = %Req.Request{
        url: URI.parse("https://api.openai.com/v1/responses"),
        method: :post,
        options: [context: context_fixture(), model: "gpt-4.1-mini"]
      }

      encoded_request = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      refute Map.has_key?(body, "include")
    end

    test "ResponsesAPI includes encrypted reasoning content for reasoning models" do
      request = %Req.Request{
        url: URI.parse("https://api.openai.com/v1/responses"),
        method: :post,
        options: [context: context_fixture(), model: "gpt-5-nano"]
      }

      encoded_request = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      assert body["include"] == ["reasoning.encrypted_content"]
    end

    test "ResponsesAPI encode_text_format transforms response_format to flattened text.format" do
      schema = [
        name: [type: :string, required: true],
        title: [type: :string, required: true]
      ]

      json_schema = ReqLLM.Schema.to_json(schema)

      # Enforce strict schema requirements
      json_schema =
        json_schema
        |> Map.put("required", Map.keys(json_schema["properties"]))
        |> Map.put("additionalProperties", false)

      response_format = %{
        type: "json_schema",
        json_schema: %{
          name: "output_schema",
          strict: true,
          schema: json_schema
        }
      }

      # Test the encode_text_format function
      text_format = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_text_format(response_format)

      # ResponsesAPI expects flattened structure: text.format.{name, strict, schema}
      # not text.format.json_schema.{name, strict, schema}
      assert text_format["format"]["type"] == "json_schema"
      assert text_format["format"]["name"] == "output_schema"
      assert text_format["format"]["strict"] == true
      assert text_format["format"]["schema"] != nil
      refute Map.has_key?(text_format["format"], "json_schema")
    end

    test "ResponsesAPI includes text parameter in request body with name at format level" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")

      schema = [
        name: [type: :string, required: true],
        title: [type: :string, required: true]
      ]

      json_schema = ReqLLM.Schema.to_json(schema)

      # Enforce strict schema requirements
      json_schema =
        json_schema
        |> Map.put("required", Map.keys(json_schema["properties"]))
        |> Map.put("additionalProperties", false)

      response_format = %{
        type: "json_schema",
        json_schema: %{
          name: "output_schema",
          strict: true,
          schema: json_schema
        }
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Generate a person"}]
          }
        ]
      }

      opts = [
        provider_options: [response_format: response_format],
        context: context,
        model: model.model
      ]

      # Create a mock request
      request = %Req.Request{
        url: URI.parse("https://api.openai.com/v1/responses"),
        method: :post,
        options: opts
      }

      # Test encode_body
      encoded_request = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      # Verify text parameter exists with correct structure
      # OpenAI ResponsesAPI expects name at text.format.name level, not text.format.json_schema.name
      assert Map.has_key?(body, "text")
      assert body["text"]["format"]["type"] == "json_schema"
      assert body["text"]["format"]["name"] == "output_schema"
      assert body["text"]["format"]["strict"] == true
      assert body["text"]["format"]["schema"] != nil
      assert body["text"]["format"]["schema"]["type"] == "object"
      assert Map.has_key?(body["text"]["format"]["schema"], "properties")
    end

    test "ResponsesAPI decode_response extracts and validates object from json_schema response" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")

      schema = [
        name: [type: :string, required: true]
      ]

      {:ok, compiled_schema} = ReqLLM.Schema.compile(schema)

      # Mock a ResponsesAPI response with JSON in output_text
      mock_response_body = %{
        "id" => "resp_test123",
        "model" => "gpt-5-nano-2025-08-07",
        "object" => "response",
        "status" => "completed",
        "output" => [],
        "output_text" => ~s({"name":"Mara Ellington"}),
        "usage" => %{
          "input_tokens" => 31,
          "output_tokens" => 594,
          "reasoning_tokens" => 576
        }
      }

      mock_resp = %Req.Response{
        status: 200,
        body: mock_response_body
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Generate a person"}]
          }
        ]
      }

      mock_req = %Req.Request{
        options: [
          context: context,
          model: model.model,
          operation: :object,
          compiled_schema: compiled_schema
        ]
      }

      # Test decode_response
      {req, resp} = ReqLLM.Providers.OpenAI.ResponsesAPI.decode_response({mock_req, mock_resp})

      assert req == mock_req
      assert %ReqLLM.Response{} = resp.body

      response = resp.body

      # The object field should be populated with the parsed and validated JSON
      assert response.object != nil
      assert response.object["name"] == "Mara Ellington"

      # The message should still contain the original JSON text
      text = ReqLLM.Response.text(response)
      assert text == ~s({"name":"Mara Ellington"})
    end
  end

  describe "attachment validation" do
    test "accepts image attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image.png", "image/png")
      message = %ReqLLM.Message{role: :user, content: [image_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "accepts jpeg, gif, and webp attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      for mime <- ~w(image/jpeg image/gif image/webp) do
        part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image", mime)
        message = %ReqLLM.Message{role: :user, content: [part]}
        context = %ReqLLM.Context{messages: [message]}

        assert {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
      end
    end

    test "Chat API rejects PDF attachments with clear error" do
      # Force a Chat API model by using an inline spec without Responses API routing
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})

      pdf_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "doc.pdf", "application/pdf")
      message = %ReqLLM.Message{role: :user, content: [pdf_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = OpenAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "only supports image attachments"
      assert error.parameter =~ "application/pdf"
    end

    test "rejects text file attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      text_part = ReqLLM.Message.ContentPart.file("content", "file.txt", "text/plain")
      message = %ReqLLM.Message{role: :user, content: [text_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = OpenAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "text/plain"
    end

    test "allows mixed text and image content" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      text_part = ReqLLM.Message.ContentPart.text("Describe this image")
      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "image.png", "image/png")
      message = %ReqLLM.Message{role: :user, content: [text_part, image_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "Responses API accepts PDF attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      pdf_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "doc.pdf", "application/pdf")
      message = %ReqLLM.Message{role: :user, content: [pdf_part]}
      context = %ReqLLM.Context{messages: [message]}

      assert {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "Responses API accepts image attachments" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      image_part = ReqLLM.Message.ContentPart.file(<<1, 2, 3>>, "photo.jpg", "image/jpeg")
      message = %ReqLLM.Message{role: :user, content: [image_part]}
      context = %ReqLLM.Context{messages: [message]}

      assert {:ok, _request} = OpenAI.prepare_request(:chat, model, context, [])
    end

    test "Responses API rejects unsupported file types" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")

      text_part = ReqLLM.Message.ContentPart.file("content", "file.txt", "text/plain")
      message = %ReqLLM.Message{role: :user, content: [text_part]}
      context = %ReqLLM.Context{messages: [message]}

      {:error, error} = OpenAI.prepare_request(:chat, model, context, [])

      assert %ReqLLM.Error.Invalid.Parameter{} = error
      assert error.parameter =~ "text/plain"
    end
  end

  describe "logprobs support" do
    test "encode_body includes logprobs when openai_logprobs is true" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          provider_options: [openai_logprobs: true]
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["logprobs"] == true
      refute Map.has_key?(decoded, "top_logprobs")
    end

    test "encode_body includes top_logprobs when openai_top_logprobs is set" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          provider_options: [openai_logprobs: true, openai_top_logprobs: 5]
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["logprobs"] == true
      assert decoded["top_logprobs"] == 5
    end

    test "encode_body omits logprobs when not requested" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      updated_request = OpenAI.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      refute Map.has_key?(decoded, "logprobs")
      refute Map.has_key?(decoded, "top_logprobs")
    end

    test "decode_response extracts logprobs into provider_meta" do
      mock_response_body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "created" => 1_677_652_288,
        "model" => "gpt-3.5-turbo",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Hello!"},
            "finish_reason" => "stop",
            "logprobs" => %{
              "content" => [
                %{"token" => "Hello", "logprob" => -0.03, "bytes" => [72], "top_logprobs" => []},
                %{"token" => "!", "logprob" => 0.0, "bytes" => [33], "top_logprobs" => []}
              ]
            }
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      }

      mock_resp = %Req.Response{status: 200, body: mock_response_body}

      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()
      mock_req = %Req.Request{options: [context: context, stream: false, model: model.model]}

      {_req, resp} = OpenAI.decode_response({mock_req, mock_resp})

      assert %ReqLLM.Response{} = resp.body
      logprobs = resp.body.provider_meta[:logprobs]

      assert is_list(logprobs)
      assert length(logprobs) == 2
      assert Enum.at(logprobs, 0)["token"] == "Hello"
      assert Enum.at(logprobs, 0)["logprob"] == -0.03
      assert Enum.at(logprobs, 1)["token"] == "!"
    end

    test "decode_response leaves provider_meta without logprobs key when not present" do
      mock_response_body = %{
        "id" => "chatcmpl-123",
        "object" => "chat.completion",
        "created" => 1_677_652_288,
        "model" => "gpt-3.5-turbo",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Hello!"},
            "finish_reason" => "stop",
            "logprobs" => nil
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      }

      mock_resp = %Req.Response{status: 200, body: mock_response_body}

      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-3.5-turbo"})
      context = context_fixture()
      mock_req = %Req.Request{options: [context: context, stream: false, model: model.model]}

      {_req, resp} = OpenAI.decode_response({mock_req, mock_resp})

      assert %ReqLLM.Response{} = resp.body
      refute Map.has_key?(resp.body.provider_meta, :logprobs)
    end

    test "decode_response extracts audio transcript as response text" do
      mock_response_body = %{
        "id" => "chatcmpl-audio",
        "object" => "chat.completion",
        "created" => 1_677_652_288,
        "model" => "gpt-audio-mini",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "audio" => %{"id" => "audio-1", "data" => "abc", "transcript" => "pong"}
            },
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 2, "total_tokens" => 12}
      }

      mock_resp = %Req.Response{status: 200, body: mock_response_body}

      {:ok, model} = ReqLLM.model("openai:gpt-audio-mini")
      context = context_fixture()
      mock_req = %Req.Request{options: [context: context, stream: false, model: model.id]}

      {_req, resp} = OpenAI.decode_response({mock_req, mock_resp})

      assert %ReqLLM.Response{} = resp.body
      assert ReqLLM.Response.text(resp.body) == "pong"
    end

    test "openai_logprobs schema option is valid" do
      valid_keys = OpenAI.provider_schema().schema |> Keyword.keys()
      assert :openai_logprobs in valid_keys
      assert :openai_top_logprobs in valid_keys
    end

    test "openai_top_logprobs rejects values outside 0-20" do
      schema = OpenAI.provider_schema()

      assert {:ok, _} = NimbleOptions.validate([openai_top_logprobs: 0], schema)
      assert {:ok, _} = NimbleOptions.validate([openai_top_logprobs: 20], schema)
      assert {:error, _} = NimbleOptions.validate([openai_top_logprobs: 21], schema)
      assert {:error, _} = NimbleOptions.validate([openai_top_logprobs: -1], schema)
    end
  end

  describe "ResponsesAPI tool encoding" do
    test "passes through built-in hosted tool definitions" do
      {:ok, model} = ReqLLM.model("openai:gpt-5-nano")

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Search the web"}]
          }
        ]
      }

      opts = [
        context: context,
        model: model.model,
        tools: [%{"type" => "web_search"}, %{"type" => "image_generation"}]
      ]

      request = %Req.Request{
        url: URI.parse("https://api.openai.com/v1/responses"),
        method: :post,
        options: opts
      }

      encoded_request = ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body(request)
      body = ReqLLM.Test.Helpers.json_body(encoded_request)

      assert Enum.map(body["tools"], & &1["type"]) == ["web_search", "image_generation"]
    end

    test "passes through the tool_search built-in and marks deferred functions" do
      {:ok, model} = ReqLLM.model("openai:gpt-5.4")

      deferred =
        ReqLLM.Tool.new!(
          name: "deferred_tool",
          description: "Loads on demand",
          parameter_schema: [name: [type: :string, required: true]],
          callback: fn _ -> {:ok, "result"} end,
          provider_options: [openai: [defer_loading: true]]
        )

      direct =
        ReqLLM.Tool.new!(
          name: "direct_tool",
          description: "Always loaded",
          parameter_schema: [name: [type: :string, required: true]],
          callback: fn _ -> {:ok, "result"} end
        )

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [%ReqLLM.Message.ContentPart{type: :text, text: "Find a tool"}]
          }
        ]
      }

      request = %Req.Request{
        url: URI.parse("https://api.openai.com/v1/responses"),
        method: :post,
        options: [
          context: context,
          model: model.model,
          tools: [%{type: "tool_search"}, direct, deferred]
        ]
      }

      body =
        request
        |> ReqLLM.Providers.OpenAI.ResponsesAPI.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      [search, direct_encoded, deferred_encoded] = body["tools"]
      assert search == %{"type" => "tool_search"}
      assert direct_encoded["name"] == "direct_tool"
      refute Map.has_key?(direct_encoded, "defer_loading")
      assert deferred_encoded["name"] == "deferred_tool"
      assert deferred_encoded["defer_loading"] == true
    end
  end

  describe "Decisions routing" do
    test "provider schema accepts safety identifiers" do
      schema = OpenAI.provider_schema()

      assert {:ok, _opts} = NimbleOptions.validate([safety_identifier: "tenant-123"], schema)
      assert {:error, _error} = NimbleOptions.validate([safety_identifier: 123], schema)
    end

    test "raw response detection selects Decisions after existing object discriminators" do
      decisions = %{
        "model" => "gpt-6-luna",
        "answers" => [%{"name" => "urgent", "type" => "predicate", "probability" => 0.9}],
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      }

      request = %Req.Request{options: %{model: "gpt-6-luna"}, private: %{}}
      response = %Req.Response{status: 200, body: decisions}
      {_request, decoded} = OpenAI.decode_response({request, response})

      assert decoded.body.object["urgent"] == %{"type" => "boolean", "probability" => 0.9}
      assert decoded.body.provider_meta["api_type"] == "decisions"

      chat = %{
        "object" => "chat.completion",
        "id" => "chat-1",
        "model" => "gpt-4o",
        "answers" => [],
        "choices" => [
          %{
            "message" => %{"role" => "assistant", "content" => "chat"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      }

      chat_request = %Req.Request{
        options: %{model: "gpt-4o", context: ReqLLM.Context.new()},
        private: %{}
      }

      {_request, chat_decoded} =
        OpenAI.decode_response({chat_request, %Req.Response{status: 200, body: chat}})

      assert ReqLLM.Response.text(chat_decoded.body) == "chat"
      assert chat_decoded.body.provider_meta["api_type"] == "chat_completions"

      responses = %{
        "object" => "response",
        "id" => "resp-1",
        "model" => "gpt-5",
        "answers" => [],
        "output" => [
          %{
            "type" => "message",
            "content" => [%{"type" => "output_text", "text" => "response"}]
          }
        ],
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      }

      responses_request = %Req.Request{
        options: %{model: "gpt-5", context: ReqLLM.Context.new()},
        private: %{}
      }

      {_request, responses_decoded} =
        OpenAI.decode_response({responses_request, %Req.Response{status: 200, body: responses}})

      assert ReqLLM.Response.text(responses_decoded.body) == "response"
      assert responses_decoded.body.provider_meta["api_type"] == "responses"
    end
  end
end

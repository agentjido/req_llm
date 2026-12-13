defmodule ReqLLM.Providers.ZaiTest do
  @moduledoc """
  Provider-level tests for Z.AI implementation.

  Requests use explicit API keys, and encoding tests only transform in-memory data.
  No shared environment or provider configuration is changed.
  Concurrent provider-registration tests preserve the Z.AI registry entries.
  """

  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1]

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Zai
  alias ReqLLM.Providers.ZaiCoder

  test "object decoding uses the first tool unless the response format selects JSON text" do
    calls =
      for name <- ["other", "structured_output"] do
        %{
          "type" => "function",
          "id" => name,
          "function" => %{"name" => name, "arguments" => Jason.encode!(%{source: name})}
        }
      end

    message = %{"role" => "assistant", "content" => ~s({"source":"text"}), "tool_calls" => calls}

    body = %{
      "id" => "r1",
      "model" => "glm-4.5",
      "usage" => %{},
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "tool_calls"}]
    }

    response = ReqLLM.HTTP.Response.new(body: body)

    model = %LLMDB.Model{provider: :zai, id: "glm-4.5"}

    for {opts, expected} <- [
          {[], "other"},
          {[provider_options: [response_format: %{"type" => "json_schema"}]], "text"}
        ],
        private <- [%{}, %{req_llm_model: model}] do
      request =
        ReqLLM.HTTP.Request.new(private: Map.merge(private, %{operation: :object, options: opts}))

      assert {:ok, %{object: %{"source" => ^expected}}} = Zai.decode_response(request, response)
    end
  end

  describe "request preparation" do
    test "zai_coder uses the coding endpoint instead of registry metadata" do
      {:ok, request} =
        ZaiCoder.prepare_request(:chat, "zai_coder:glm-4.5-flash", "Hello", api_key: "test")

      assert request.base_url == "https://api.z.ai/api/coding/paas/v4"
    end

    test "zai_coder preserves explicit base_url overrides" do
      {:ok, request} =
        ZaiCoder.prepare_request(:chat, "zai_coder:glm-4.5-flash", "Hello",
          api_key: "test",
          base_url: "https://proxy.example.com/v1"
        )

      assert request.base_url == "https://proxy.example.com/v1"
    end
  end

  describe "build_body/4" do
    test "both endpoints translate named tools and include usage for streams" do
      tool =
        ReqLLM.Tool.new!(name: "search", description: "Search", callback: fn _ -> {:ok, "ok"} end)

      context = Context.new([Context.user("Find Oslo")])

      for {provider, spec} <- [{Zai, "zai:glm-4.5"}, {ZaiCoder, "zai_coder:glm-4.5-flash"}],
          choice <- [
            %{type: "function", name: "search"},
            %{type: "function", function: %{name: "search"}}
          ] do
        model = ReqLLM.model!(spec)

        {opts, []} =
          provider.translate_options(:chat, model,
            stream: true,
            tools: [tool],
            tool_choice: choice,
            provider_options: [
              thinking: %{type: "disabled"},
              response_format: %{type: "json_object"}
            ]
          )

        body = provider.build_body(:chat, model, context, opts) |> decoded_request_body()
        assert body["tool_choice"] == "auto"
        assert [%{"type" => "function", "function" => %{"name" => "search"}}] = body["tools"]
        assert body["thinking"] == %{"type" => "disabled"}
        assert body["response_format"] == %{"type" => "json_object"}
        assert body["stream"] == true
        assert body["stream_options"] == %{"include_usage" => true}
      end
    end

    test "drops assistant thinking parts when encoding history" do
      {:ok, model} = ReqLLM.model("zai:glm-4.5")

      context =
        Context.new([
          Context.user("Hi"),
          Context.assistant([ContentPart.thinking("internal"), ContentPart.text("hello")]),
          Context.user("What did you say?")
        ])

      decoded =
        Zai.build_body(:chat, model, context, stream: false)
        |> decoded_request_body()

      for key <- ~w(stream_options tools tool_choice thinking response_format) do
        refute Map.has_key?(decoded, key)
      end

      [_user_msg, assistant_msg, _followup_msg] = decoded["messages"]

      assert assistant_msg["role"] == "assistant"
      assert assistant_msg["content"] == "hello"
    end

    test "handles map content parts with string keys" do
      {:ok, model} = ReqLLM.model("zai:glm-4.5")

      context =
        Context.new([
          Context.assistant([
            %{"type" => "thinking", "thinking" => "internal"},
            %{"type" => "text", "text" => "hello"}
          ]),
          Context.user("repeat")
        ])

      decoded =
        Zai.build_body(:chat, model, context, stream: false)
        |> decoded_request_body()

      [assistant_msg, user_msg] = decoded["messages"]

      assert assistant_msg["content"] == "hello"
      assert user_msg["content"] == "repeat"
    end

    test "includes tool_call_id and name on tool result messages" do
      {:ok, model} = ReqLLM.model("zai:glm-4.5")

      context =
        Context.new([
          Context.user("What's the weather?"),
          Context.assistant("",
            tool_calls: [{"get_weather", %{"city" => "Shanghai"}, id: "call_123"}]
          ),
          Context.tool_result("call_123", "get_weather", "{\"temp\": 20}")
        ])

      decoded =
        Zai.build_body(:chat, model, context, stream: false)
        |> decoded_request_body()

      [_user_msg, assistant_msg, tool_result_msg] = decoded["messages"]

      assert assistant_msg["role"] == "assistant"
      assert tool_result_msg["role"] == "tool"
      assert tool_result_msg["tool_call_id"] == "call_123"
      assert tool_result_msg["name"] == "get_weather"
      assert tool_result_msg["content"] == "{\"temp\": 20}"
    end
  end

  test "chat converts mixed tool calls to functions and removes hidden parts" do
    model = %LLMDB.Model{id: "glm-4.5", provider: :zai}

    message = %{
      Context.assistant("reply")
      | tool_calls: [],
        content: [
          %{type: :text, text: "reply"},
          %{type: :thinking, text: "hidden"},
          %{
            "type" => "tool_call",
            "id" => "c1",
            "name" => "weather",
            "input" => %{city: "Paris"}
          },
          %{type: :tool_call, tool_call_id: "c2", tool_name: "time", arguments: "{}"},
          %{"type" => "tool_call", "id" => "invalid"}
        ]
    }

    images = %{
      Context.user("images")
      | content: [
          ContentPart.image("x", "image/png"),
          ContentPart.image_url("https://example.org/a"),
          %{type: :image_url, url: "b"},
          %{"type" => "image_url", "url" => "c"},
          %{"type" => "image_url", "image_url" => %{"url" => "d"}}
        ]
    }

    body = Zai.build_body(:chat, model, %Context{messages: [images, message]}, [])
    assert [user, %{content: "reply", tool_calls: [weather, time]}] = body.messages

    assert Enum.map(user.content, & &1.image_url.url) == [
             "data:image/png;base64,eA==",
             "https://example.org/a",
             "b",
             "c",
             "d"
           ]

    assert weather.function.name == "weather"
    assert Jason.decode!(weather.function.arguments) == %{"city" => "Paris"}
    assert time == %{type: "function", id: "c2", function: %{name: "time", arguments: "{}"}}
  end

  test "embedding options and usage retain provider values without chat choices" do
    model = %LLMDB.Model{id: "fallback", provider_model_id: "wire", provider: :zai}

    body =
      Zai.build_body(:embedding, model, nil,
        text: "in",
        provider_options: [dimensions: 3, encoding_format: "base64"]
      )

    assert %{model: "wire", input: "in", dimensions: 3, encoding_format: "base64"} = body
    usage = %{"completion_tokens" => 9, "prompt_tokens_details" => %{"cached_tokens" => 2}}
    result = %{"usage" => usage}
    assert {:ok, ^usage} = Zai.extract_usage(result, model)
    assert {:error, :no_usage} = Zai.extract_usage(%{}, model)
    choices = [%{"message" => %{"reasoning_content" => "why"}}]

    assert {:ok, %{cached_tokens: 2, reasoning_tokens: 9}} =
             Zai.extract_usage(Map.put(result, "choices", choices), model)

    req = ReqLLM.HTTP.Request.new(private: %{operation: :embedding})

    assert {:ok, ^result} =
             Zai.decode_response(
               req,
               ReqLLM.HTTP.Response.new(status: 200, body: Jason.encode!(result))
             )
  end
end

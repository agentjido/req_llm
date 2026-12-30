defmodule ReqLLM.Providers.ZaiTest do
  @moduledoc """
  Provider-level tests for Z.AI implementation.

  Requests use explicit API keys, and encoding tests only transform in-memory data.
  No shared environment or provider configuration is changed.
  Concurrent provider-registration tests preserve the Z.AI registry entries.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Zai
  alias ReqLLM.Providers.ZaiCoder

  describe "request preparation" do
    test "zai_coder uses the coding endpoint instead of registry metadata" do
      {:ok, request} =
        ZaiCoder.prepare_request(:chat, "zai_coder:glm-4.5-flash", "Hello", api_key: "test")

      assert request.options[:base_url] == "https://api.z.ai/api/coding/paas/v4"
    end

    test "zai_coder streams use the coding endpoint and respect explicit overrides" do
      {:ok, model} = ReqLLM.model("zai_coder:glm-4.5-flash")
      {:ok, context} = Context.normalize("Hello")

      for {opts, host, path} <- [
            {[], "api.z.ai", "/api/coding/paas/v4/chat/completions"},
            {[base_url: "https://proxy.example.com/v1"], "proxy.example.com",
             "/v1/chat/completions"}
          ] do
        {:ok, request} =
          ZaiCoder.attach_stream(model, context, [api_key: "test"] ++ opts, ReqLLM.Finch)

        assert request.scheme == :https
        assert request.host == host
        assert request.path == path
      end
    end

    test "zai_coder preserves explicit base_url overrides" do
      {:ok, request} =
        ZaiCoder.prepare_request(:chat, "zai_coder:glm-4.5-flash", "Hello",
          api_key: "test",
          base_url: "https://proxy.example.com/v1"
        )

      assert request.options[:base_url] == "https://proxy.example.com/v1"
    end
  end

  describe "encode_body/1" do
    test "drops assistant thinking parts when encoding history" do
      {:ok, model} = ReqLLM.model("zai:glm-4.5")

      context =
        Context.new([
          Context.user("Hi"),
          Context.assistant([ContentPart.thinking("internal"), ContentPart.text("hello")]),
          Context.user("What did you say?")
        ])

      request = %Req.Request{options: [context: context, model: model.model, stream: false]}

      encoded_request = Zai.encode_body(request)
      decoded = ReqLLM.Test.Helpers.json_body(encoded_request)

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

      request = %Req.Request{options: [context: context, model: model.model, stream: false]}

      encoded_request = Zai.encode_body(request)
      decoded = ReqLLM.Test.Helpers.json_body(encoded_request)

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

      request = %Req.Request{options: [context: context, model: model.model, stream: false]}

      encoded_request = Zai.encode_body(request)
      decoded = ReqLLM.Test.Helpers.json_body(encoded_request)

      [_user_msg, assistant_msg, tool_result_msg] = decoded["messages"]

      assert assistant_msg["role"] == "assistant"
      assert tool_result_msg["role"] == "tool"
      assert tool_result_msg["tool_call_id"] == "call_123"
      assert tool_result_msg["name"] == "get_weather"
      assert tool_result_msg["content"] == "{\"temp\": 20}"
    end
  end

  describe "request wire format" do
    test "both Z.AI adapters translate named choices but keep automatic and required choices" do
      for provider <- [Zai, ZaiCoder],
          choice <- [
            %{type: "tool", name: "search"},
            %{type: "function", function: %{name: "search"}}
          ] do
        assert {[tool_choice: "auto"], []} =
                 provider.translate_options(:chat, nil, tool_choice: choice)

        assert {[tool_choice: "required"], []} =
                 provider.translate_options(:chat, nil, tool_choice: "required")
      end
    end

    test "replayed tool-call parts keep their IDs without duplicating arguments or leaking thinking" do
      parts = [
        %{"type" => "thinking", "text" => "internal"},
        %{"type" => "tool_call", "id" => "a", "name" => "lookup", "arguments" => ~s({"id":1})},
        %{type: :tool_call, tool_call_id: "b", tool_name: "lookup", input: %{"id" => 2}},
        %{type: :tool_call, name: "no_id", input: %{}},
        %{type: :text, text: "visible"}
      ]

      context = %Context{messages: [%ReqLLM.Message{role: :assistant, content: parts}]}

      body =
        encode(%{
          context: context,
          stream: true,
          provider_options: [thinking: %{type: "enabled"}]
        })

      assert body["stream_options"] == %{"include_usage" => true}
      assert body["thinking"] == %{"type" => "enabled"}
      assert [%{"content" => "visible", "tool_calls" => [first, second]}] = body["messages"]
      assert first["id"] == "a"
      assert second["id"] == "b"
      assert first["function"] == %{"name" => "lookup", "arguments" => ~s({"id":1})}
      assert second["function"] == %{"name" => "lookup", "arguments" => ~s({"id":2})}
    end

    test "mixed images retain the media type and order of both remote and inline parts" do
      url = "https://example.invalid/avatar"

      parts = [
        ContentPart.image(<<1, 2>>, "image/jpeg"),
        ContentPart.image_url(url),
        %{"type" => "image_url", "image_url" => %{"url" => url}}
      ]

      context = %Context{messages: [%ReqLLM.Message{role: :user, content: parts}]}
      assert [%{"content" => images}] = encode(%{context: context})["messages"]

      assert Enum.map(images, &get_in(&1, ["image_url", "url"])) == [
               "data:image/jpeg;base64,AQI=",
               url,
               url
             ]
    end

    test "embedding requests contain input and dimensions without chat fields" do
      assert encode(%{
               operation: :embedding,
               model: "embedding-3",
               text: ["a", "b"],
               user: "caller",
               provider_options: [dimensions: 256, encoding_format: "base64"]
             }) ==
               %{
                 "model" => "embedding-3",
                 "input" => ["a", "b"],
                 "user" => "caller",
                 "dimensions" => 256,
                 "encoding_format" => "base64"
               }
    end
  end

  describe "structured replies" do
    test "a binary JSON response retains history, reasoning usage and nested cache counts" do
      msg = %{"content" => ~s({"ok":true}), "reasoning_content" => "consider"}

      usage = %{
        "prompt_tokens" => 7,
        "completion_tokens" => 3,
        "total_tokens" => 10,
        "cached_tokens" => 2,
        "prompt_tokens_details" => %{"cached_tokens" => 5}
      }

      for format <- [%{type: "json_schema"}, %{"type" => "json_schema"}] do
        reply = decode(msg, usage, response_format: format)
        assert reply.object == %{"ok" => true}

        assert reply.usage == %{
                 input_tokens: 7,
                 output_tokens: 3,
                 total_tokens: 10,
                 cached_tokens: 5,
                 reasoning_tokens: 3
               }

        assert [user, assistant] = reply.context.messages
        assert user.role == :user
        assert assistant == reply.message
      end
    end

    test "tools and JSON schema output do not convert invalid arguments to a successful result" do
      for {args, expected} <- [{~s({"count":1}), %{"count" => 1}}, {"invalid", nil}] do
        tool = %{
          "id" => "call",
          "type" => "function",
          "function" => %{"name" => "structured_output", "arguments" => args}
        }

        assert decode(%{"tool_calls" => [tool], "content" => nil}, %{}, []).object == expected

        assert decode(%{"content" => args}, %{}, response_format: %{type: "json_schema"}).object ==
                 expected
      end
    end

    test "a reply without usage still appends its message to the request context" do
      reply = decode(%{"content" => "done"}, nil, [])
      assert ReqLLM.Response.text(reply) == "done"
      assert [_, assistant] = reply.context.messages
      assert assistant == reply.message
      assert Zai.extract_usage(%{}, nil) == {:error, :no_usage}
    end
  end

  defp encode(opts) do
    %Req.Request{options: Map.put_new(opts, :model, "glm-4.5")}
    |> Zai.encode_body()
    |> ReqLLM.Test.Helpers.json_body()
  end

  defp decode(message, usage, opts) do
    context = Context.new([Context.user("question")])

    request = %Req.Request{
      options: %{
        model: "glm-4.5",
        operation: :object,
        context: context,
        provider_options: opts,
        json_repair: false
      }
    }

    choice = %{"message" => Map.put(message, "role", "assistant"), "finish_reason" => "stop"}
    body = %{"id" => "resp-test", "model" => "glm-4.5", "choices" => [choice]}
    body = if usage, do: Map.put(body, "usage", usage), else: body
    response = %Req.Response{status: 200, body: Jason.encode!(body)}
    {^request, %{body: reply}} = Zai.decode_response({request, response})
    reply
  end
end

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
end

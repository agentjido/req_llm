defmodule ReqLLM.ResponseClassificationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Response

  defp response(opts) do
    struct!(
      Response,
      Map.merge(
        %{id: "resp_1", model: "test-model", context: Context.new(), message: nil},
        Map.new(opts)
      )
    )
  end

  defp tool_message(tool_calls) do
    %Message{role: :assistant, content: [], tool_calls: tool_calls, metadata: %{}}
  end

  describe "classify/1 finish reasons" do
    test "maps provider finish reason strings to the canonical atoms" do
      expected = %{
        "stop" => :stop,
        "completed" => :stop,
        "end_turn" => :stop,
        "tool_calls" => :tool_calls,
        "tool_use" => :tool_calls,
        "length" => :length,
        "max_tokens" => :length,
        "max_output_tokens" => :length,
        "content_filter" => :content_filter,
        "error" => :error,
        "cancelled" => :cancelled,
        "incomplete" => :incomplete,
        "unknown" => :unknown
      }

      for {raw, canonical} <- expected do
        assert Response.classify(response(finish_reason: raw)).finish_reason == canonical,
               "expected #{inspect(raw)} to classify as #{inspect(canonical)}"
      end
    end

    test "accepts atom finish reasons and keeps nil as nil" do
      assert Response.classify(response(finish_reason: :max_tokens)).finish_reason == :length
      assert Response.classify(response(finish_reason: nil)).finish_reason == nil
    end

    test "classifies non-string, non-atom finish reasons as :unknown" do
      result = Response.classify(response(finish_reason: {:provider, "weird"}))

      assert result.finish_reason == :unknown
      assert result.type == :final_answer
    end
  end

  describe "classify/1 tool call normalization" do
    test "normalizes nil and structured ids and non-map arguments" do
      message =
        tool_message([
          %{id: nil, name: "first", arguments: nil},
          %{id: {:ref, 1}, name: "second", arguments: ~s(["not", "a", "map"])},
          %{id: 7, name: "third", arguments: ~s({"ok":true})}
        ])

      result = Response.classify(response(message: message))

      assert result.type == :tool_calls

      assert result.tool_calls == [
               %{id: "", name: "first", arguments: %{}},
               %{id: "{:ref, 1}", name: "second", arguments: %{}},
               %{id: "7", name: "third", arguments: %{"ok" => true}}
             ]
    end

    test "normalizes string-keyed flat tool calls and keeps builtin flags" do
      message =
        tool_message([
          %{"id" => "ws_1", "name" => "web_search", "arguments" => %{}, "builtin?" => true},
          %{"id" => "call_1", "name" => "lookup", "arguments" => ~s({"q":"x"})}
        ])

      result = Response.classify(response(message: message))

      assert result.type == :tool_calls

      assert result.tool_calls == [
               %{id: "ws_1", name: "web_search", arguments: %{}, builtin?: true},
               %{id: "call_1", name: "lookup", arguments: %{"q" => "x"}}
             ]
    end
  end

  describe "decode_object/3" do
    test "returns an error when the decoded response has no tool calls" do
      body = %{
        "id" => "chatcmpl_1",
        "object" => "chat.completion",
        "model" => "gpt-4o",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Plain text"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 2, "total_tokens" => 3}
      }

      assert {:error,
              %ReqLLM.Error.API.Response{reason: "No structured output found in response"}} =
               Response.decode_object(body, "openai:gpt-4o", name: [type: :string])
    end
  end
end

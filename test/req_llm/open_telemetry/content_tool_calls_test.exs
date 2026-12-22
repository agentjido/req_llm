defmodule ReqLLM.OpenTelemetry.ContentToolCallsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.OpenTelemetry.Content

  defp input(messages),
    do: Content.request_event_attributes(%{request_payload: %{messages: messages}})

  defp output(payload, finish_reason \\ nil) do
    Content.response_event_attributes(%{response_payload: payload, finish_reason: finish_reason})
  end

  describe "input messages from map payloads" do
    test "treats a string system role as system instructions" do
      attrs =
        input([
          %{"role" => "system", "content" => [%{"type" => :text, "text" => "be brief"}]},
          %{"role" => "user", "content" => [%{type: :text, text: "hi"}]}
        ])

      assert attrs["gen_ai.system_instructions"] == [%{"type" => "text", "content" => "be brief"}]

      assert attrs["gen_ai.input.messages"] == [
               %{"role" => "user", "parts" => [%{"type" => "text", "content" => "hi"}]}
             ]
    end

    test "drops non-map messages, non-string roles and parts that cannot be rendered" do
      attrs =
        input([
          "not a message",
          %{role: 42, content: [%{type: :text, text: "numeric role"}]},
          %{content: [%{type: :text, text: "missing role"}]},
          %{"role" => nil, "content" => "nil role"},
          %{
            role: :user,
            content: [
              %{type: :text, text: ""},
              %{type: :image_url, url: ""},
              "loose string",
              %{type: :text, text: "kept"}
            ]
          }
        ])

      assert attrs["gen_ai.input.messages"] == [
               %{"role" => "user", "parts" => [%{"type" => "text", "content" => "kept"}]}
             ]
    end

    test "renders map tool calls in nested and flat shapes and decodes JSON arguments" do
      attrs =
        input([
          %{
            role: :assistant,
            content: [],
            tool_calls: [
              %{id: "call_1", function: %{name: "weather", arguments: ~s({"city":"Paris"})}},
              %{"id" => "call_2", "name" => "lookup", "arguments" => %{"id" => 7}},
              %{id: "call_3", function: %{name: "broken", arguments: "{not json"}},
              %{function: %{name: "missing_id", arguments: "{}"}},
              "not a tool call"
            ]
          }
        ])

      assert attrs["gen_ai.input.messages"] == [
               %{
                 "role" => "assistant",
                 "parts" => [
                   %{
                     "type" => "tool_call",
                     "id" => "call_1",
                     "name" => "weather",
                     "arguments" => %{"city" => "Paris"}
                   },
                   %{
                     "type" => "tool_call",
                     "id" => "call_2",
                     "name" => "lookup",
                     "arguments" => %{"id" => 7}
                   },
                   %{
                     "type" => "tool_call",
                     "id" => "call_3",
                     "name" => "broken",
                     "arguments" => "{not json"
                   }
                 ]
               }
             ]
    end

    test "renders tool results from structured output before message text" do
      attrs =
        input([
          %{
            role: :tool,
            tool_call_id: "call_1",
            metadata: %{"tool_output" => %{"temp" => 21}},
            content: [%{type: :text, text: "ignored text"}]
          },
          %{
            role: "tool",
            tool_call_id: "call_2",
            content: [
              %{type: :text, text: "sunny, "},
              %{type: :text, text: ""},
              %{type: :image, media_type: "image/png"},
              %{type: :text, text: "21C"}
            ]
          }
        ])

      assert attrs["gen_ai.input.messages"] == [
               %{
                 "role" => "tool",
                 "parts" => [
                   %{
                     "type" => "tool_call_response",
                     "id" => "call_1",
                     "response" => %{"temp" => 21}
                   }
                 ]
               },
               %{
                 "role" => "tool",
                 "parts" => [
                   %{"type" => "tool_call_response", "id" => "call_2", "response" => "sunny, 21C"}
                 ]
               }
             ]
    end

    test "falls back to content parts for tool messages without an id or a result" do
      attrs =
        input([
          %Message{role: :tool, content: [ContentPart.text("orphan result")]},
          %{
            role: :tool,
            tool_call_id: "call_9",
            content: [%{type: :image_url, url: "https://x/y.png"}]
          }
        ])

      assert attrs["gen_ai.input.messages"] == [
               %{
                 "role" => "tool",
                 "parts" => [%{"type" => "text", "content" => "orphan result"}]
               },
               %{
                 "role" => "tool",
                 "parts" => [
                   %{"type" => "uri", "uri" => "https://x/y.png", "modality" => "image"}
                 ]
               }
             ]
    end
  end

  describe "tool definitions" do
    test "omits empty parameter schemas and ignores non-map tools" do
      attrs =
        Content.request_event_attributes(%{
          request_payload: %{
            messages: [],
            tools: [
              %{name: "no_params", parameter_schema: nil},
              %{"name" => "empty_params", "parameter_schema" => []},
              "not a tool"
            ]
          }
        })

      assert attrs["gen_ai.tool.definitions"] == [
               %{"type" => "function", "name" => "no_params"},
               %{"type" => "function", "name" => "empty_params"}
             ]
    end

    test "returns no definitions when the request payload is not a map" do
      assert Content.tool_definitions(%{request_payload: "raw"}) == []
    end
  end

  describe "output messages" do
    test "uses the last context message when the response payload has no message" do
      payload = %{
        message: nil,
        context: %{
          messages: [
            %{role: :user, content: [%{type: :text, text: "question"}]},
            %{role: :assistant, content: [%{type: :text, text: "answer"}]}
          ]
        }
      }

      assert output(payload, :stop)["gen_ai.output.messages"] == [
               %{
                 "role" => "assistant",
                 "parts" => [%{"type" => "text", "content" => "answer"}],
                 "finish_reason" => "stop"
               }
             ]
    end

    test "returns nothing for payloads without a message or context" do
      assert output(%{message: nil, context: nil}) == %{}
      assert output(nil) == %{}
      assert output("opaque") == %{}
    end

    test "maps finish reasons onto the GenAI message vocabulary" do
      message = %{role: :assistant, content: [%{type: :text, text: "x"}]}

      reasons =
        for reason <- [:tool_calls, "tool_calls", "length", :content_filter, {:other, 1}] do
          [rendered] = output(%{message: message}, reason)["gen_ai.output.messages"]
          rendered["finish_reason"]
        end

      assert reasons == ["tool_call", "tool_call", "length", "content_filter", "{:other, 1}"]
    end

    test "JSON-encodes output messages for span attributes" do
      message = %{role: :assistant, content: [%{type: :text, text: "x"}]}

      assert [encoded] = Content.output_messages(%{response_payload: %{message: message}})

      assert Jason.decode!(encoded) == %{
               "role" => "assistant",
               "parts" => [%{"type" => "text", "content" => "x"}]
             }
    end
  end
end

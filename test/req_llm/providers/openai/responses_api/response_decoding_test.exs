defmodule Provider.OpenAI.ResponsesAPI.ResponseDecodingTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.OpenAI.ResponsesAPIHelpers,
    only: [decode_response: 2, decode_response: 3, refusal_message_item: 2]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  describe "decode_response/2" do
    test "decodes successful response with output_text field" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" => "Hello world",
        "usage" => %{
          "input_tokens" => 10,
          "output_tokens" => 20
        }
      }

      assert {:ok, %ReqLLM.Response{} = response} = decode_response(200, response_body)
      assert response.id == "resp_123"
      assert response.model == "gpt-5"
      assert response.message.role == :assistant
      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == "Hello world"
      assert response.usage.input_tokens == 10
      assert response.usage.output_tokens == 20
      assert response.usage.total_tokens == 30
    end

    test "decodes response with message segments" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "message",
            "content" => [
              %{"type" => "output_text", "text" => "Part 1 "},
              %{"type" => "output_text", "text" => "Part 2"}
            ]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == "Part 1 Part 2"
    end

    test "decodes a refusal as text with content_filter and the refusal retained" do
      refusal = "I'm sorry, I can't help with that."

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "status" => "completed",
        "output" => [refusal_message_item("msg_1", refusal)],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [%ReqLLM.Message.ContentPart{type: :text, text: ^refusal}] =
               response.message.content

      assert response.finish_reason == :content_filter
      assert response.provider_meta["refusals"] == [refusal]
      assert ReqLLM.Response.refusals(response) == [refusal]
    end

    test "a refusal takes precedence over tool calls for the finish reason" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "status" => "completed",
        "output" => [
          refusal_message_item("msg_1", "I can't help with that."),
          %{
            "type" => "function_call",
            "call_id" => "call_1",
            "name" => "lookup",
            "arguments" => ~s({"q":"docs"})
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.finish_reason == :content_filter
    end

    test "generate_object with a refusal skips object extraction" do
      {:ok, compiled_schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])
      refusal = "I'm sorry, I can't help with that."

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "status" => "completed",
        "output" => [refusal_message_item("msg_1", refusal)],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, %ReqLLM.Response{object: nil, finish_reason: :content_filter} = response} =
               decode_object_response(response_body, %{compiled_schema: compiled_schema})

      refute Map.has_key?(response.provider_meta, :object_parse_error)
      assert ReqLLM.Response.refusals(response) == [refusal]
    end

    test "decodes a phased refusal as text with the phase" do
      refusal = "I can't help with that."

      item =
        "msg_1"
        |> refusal_message_item(refusal)
        |> Map.put("phase", "final_answer")

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "status" => "completed",
        "output" => [item],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [
               %ReqLLM.Message.ContentPart{
                 type: :text,
                 text: ^refusal,
                 metadata: %{phase: "final_answer"}
               }
             ] = response.message.content

      assert response.finish_reason == :content_filter
    end

    test "deduplicates identical commentary and final_answer message segments" do
      text = "Do you want a shortcut for all users or just the current user?"

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "message",
            "phase" => "commentary",
            "content" => [%{"type" => "output_text", "text" => text}]
          },
          %{
            "type" => "message",
            "phase" => "final_answer",
            "content" => [%{"type" => "output_text", "text" => text}]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == text
      assert part.metadata == %{phase: "final_answer"}
    end

    test "keeps distinct commentary and final_answer message segments as separate parts" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "message",
            "phase" => "commentary",
            "content" => [%{"type" => "output_text", "text" => "Let me check that. "}]
          },
          %{
            "type" => "message",
            "phase" => "final_answer",
            "content" => [%{"type" => "output_text", "text" => "Here is the result."}]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.message.content == [
               ReqLLM.Message.ContentPart.text("Let me check that. ", %{phase: "commentary"}),
               ReqLLM.Message.ContentPart.text("Here is the result.", %{phase: "final_answer"})
             ]

      assert ReqLLM.Response.text(response) == "Let me check that. Here is the result."
    end

    test "preserves single-message phase metadata" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "message",
            "phase" => "final_answer",
            "content" => [%{"type" => "output_text", "text" => "Root cause found."}]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.message.metadata[:response_id] == "resp_123"
      assert response.message.metadata[:phase] == "final_answer"
      refute Map.has_key?(response.message.metadata, :phase_items)
    end

    test "preserves ordered phase_items for multi-segment phased output" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "message",
            "phase" => "commentary",
            "content" => [%{"type" => "output_text", "text" => "Inspecting logs. "}]
          },
          %{
            "type" => "message",
            "phase" => "final_answer",
            "content" => [%{"type" => "output_text", "text" => "Cache race confirmed."}]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.message.metadata[:response_id] == "resp_123"

      assert response.message.metadata[:phase_items] == [
               %{
                 "phase" => "commentary",
                 "content" => [%{"type" => "output_text", "text" => "Inspecting logs. "}]
               },
               %{
                 "phase" => "final_answer",
                 "content" => [%{"type" => "output_text", "text" => "Cache race confirmed."}]
               }
             ]
    end

    test "decodes response with direct output_text segments" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{"type" => "output_text", "text" => "Direct text"}
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == "Direct text"
    end

    test "aggregates text from multiple sources" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" => "Top level ",
        "output" => [
          %{
            "type" => "message",
            "content" => [%{"type" => "output_text", "text" => "message "}]
          },
          %{"type" => "output_text", "text" => "direct"}
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == "Top level message direct"
    end

    test "decodes reasoning summary" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{"type" => "reasoning", "summary" => "Thinking about this..."}
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [thinking_part] = response.message.content
      assert thinking_part.type == :thinking
      assert thinking_part.text == "Thinking about this..."
    end

    test "extracts reasoning summary text via Response.thinking/1" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "reasoning",
            "id" => "rs_123",
            "summary" => [
              %{"type" => "summary_text", "text" => "Determining if 143 is prime..."}
            ]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert ReqLLM.Response.thinking(response) == "Determining if 143 is prime..."
    end

    test "decodes reasoning content" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "reasoning",
            "content" => [
              %{"text" => "Step 1 "},
              %{"text" => "Step 2"}
            ]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [thinking_part] = response.message.content
      assert thinking_part.type == :thinking
      assert thinking_part.text == "Step 1 Step 2"
    end

    test "aggregates reasoning from summary and content" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "reasoning",
            "summary" => "Summary ",
            "content" => [%{"text" => "details"}]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [thinking_part] = response.message.content
      assert thinking_part.type == :thinking
      assert thinking_part.text == "Summary details"
    end

    test "decodes tool calls" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_abc",
            "name" => "get_weather",
            "arguments" => ~s({"location": "NYC"})
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [tool_call] = response.message.tool_calls
      assert tool_call.id == "call_abc"
      assert tool_call.function.name == "get_weather"
      assert Jason.decode!(tool_call.function.arguments) == %{"location" => "NYC"}
    end

    test "decodes builtin tool calls as non-actionable final answers" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "status" => "completed",
        "output" => [
          %{
            "type" => "web_search_call",
            "id" => "ws_1",
            "status" => "completed",
            "action" => %{"type" => "search", "query" => "elixir"}
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.finish_reason == :stop
      assert [tool_call] = response.message.tool_calls
      assert ReqLLM.ToolCall.builtin?(tool_call)
      assert tool_call.id == "ws_1"
      assert tool_call.function.name == "web_search_call"

      assert Jason.decode!(tool_call.function.arguments) == %{
               "action" => %{"type" => "search", "query" => "elixir"}
             }

      assert ReqLLM.ToolCall.metadata(tool_call) == %{status: "completed"}
      assert ReqLLM.Response.classify(response).type == :final_answer
    end

    test "keeps a failed builtin call's status in its metadata, off the arguments" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "status" => "completed",
        "output" => [
          %{
            "type" => "web_search_call",
            "id" => "ws_1",
            "status" => "failed",
            "action" => %{"type" => "search", "query" => "elixir"}
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [tool_call] = response.message.tool_calls
      assert ReqLLM.ToolCall.metadata(tool_call) == %{status: "failed"}
      refute Map.has_key?(Jason.decode!(tool_call.function.arguments), "status")
    end

    test "handles malformed tool call arguments" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_abc",
            "name" => "get_weather",
            "arguments" => "invalid json"
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [tool_call] = response.message.tool_calls
      assert tool_call.id == "call_abc"
      assert tool_call.function.name == "get_weather"
      assert tool_call.function.arguments == "invalid json"
    end

    test "normalizes usage with reasoning_tokens" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" => "Hello",
        "usage" => %{
          "input_tokens" => 10,
          "output_tokens" => 20,
          "output_tokens_details" => %{
            "reasoning_tokens" => 5
          }
        }
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.usage.input_tokens == 10
      assert response.usage.output_tokens == 20
      assert response.usage.total_tokens == 30
    end

    test "returns error for non-200 status" do
      assert {:error, %ReqLLM.Error.API.Response{} = result} =
               decode_response(500, %{"error" => "boom"})

      assert result.status == 500
      assert result.reason == "OpenAI Responses API error"
    end

    test "handles missing usage gracefully" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" => "Hello"
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.usage.input_tokens == 0
      assert response.usage.output_tokens == 0
      assert response.usage.total_tokens == 0
    end

    test "handles malformed usage gracefully" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" => "Hello",
        "usage" => "invalid"
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.usage.input_tokens == 0
      assert response.usage.output_tokens == 0
      assert response.usage.total_tokens == 0
      assert response.usage.usage_reported == %{input: false, output: false}
    end

    test "collects code_interpreter output items in provider_meta" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "message",
            "content" => [%{"type" => "output_text", "text" => "The result is 4."}]
          },
          %{
            "type" => "code_interpreter_call",
            "id" => "ci_xxx",
            "code" => "print(2+2)",
            "status" => "completed"
          },
          %{
            "type" => "code_interpreter_logs",
            "call_id" => "ci_xxx",
            "logs" => "4\n"
          },
          %{
            "type" => "code_interpreter_interpretation",
            "call_id" => "ci_xxx",
            "text" => "The result is 4."
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == "The result is 4."
      assert response.message.tool_calls == nil

      assert [call, logs, interpretation] =
               get_in(response.provider_meta, ["code_interpreter", "items"])

      assert call["type"] == "code_interpreter_call"
      assert call["id"] == "ci_xxx"
      assert logs["type"] == "code_interpreter_logs"
      assert logs["logs"] == "4\n"
      assert interpretation["type"] == "code_interpreter_interpretation"
      assert interpretation["text"] == "The result is 4."
    end

    test "preserves code_interpreter_call outputs in provider_meta" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "code_interpreter_call",
            "id" => "ci_xxx",
            "code" => "print(2+2)",
            "status" => "completed",
            "outputs" => [
              %{"type" => "code_interpreter_logs", "logs" => "4\n"},
              %{"type" => "code_interpreter_interpretation", "text" => "Four."}
            ]
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [item] = get_in(response.provider_meta, ["code_interpreter", "items"])
      assert item["type"] == "code_interpreter_call"
      assert [logs, interpretation] = item["outputs"]
      assert logs["type"] == "code_interpreter_logs"
      assert logs["logs"] == "4\n"
      assert interpretation["type"] == "code_interpreter_interpretation"
      assert interpretation["text"] == "Four."
    end

    test "counts code_interpreter usage in tool_usage" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "code_interpreter_call",
            "id" => "ci_xxx",
            "code" => "print(2+2)",
            "status" => "completed"
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert response.usage.tool_usage == %{code_interpreter: %{count: 1, unit: :call}}
    end

    test "keeps text and function calls separate from code_interpreter items" do
      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output" => [
          %{
            "type" => "message",
            "content" => [%{"type" => "output_text", "text" => "The result is 4."}]
          },
          %{
            "type" => "function_call",
            "call_id" => "call_123",
            "name" => "get_weather",
            "arguments" => ~s({"location":"SF"})
          },
          %{
            "type" => "code_interpreter_call",
            "id" => "ci_xxx",
            "code" => "print(2+2)",
            "status" => "completed"
          }
        ],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body)

      assert [part] = response.message.content
      assert part.type == :text
      assert part.text == "The result is 4."

      assert [%ReqLLM.ToolCall{function: %{name: "get_weather"}}] = response.message.tool_calls
      assert response.usage.tool_usage == %{code_interpreter: %{count: 1, unit: :call}}

      assert [call] = get_in(response.provider_meta, ["code_interpreter", "items"])
      assert call["type"] == "code_interpreter_call"
      assert call["id"] == "ci_xxx"
    end

    test "appends message to request context" do
      msg = %ReqLLM.Message{
        role: :user,
        content: [%ReqLLM.Message.ContentPart{type: :text, text: "Hello"}]
      }

      context = %ReqLLM.Context{messages: [msg]}

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" => "Hi",
        "usage" => %{"input_tokens" => 5, "output_tokens" => 10}
      }

      assert {:ok, response} = decode_response(200, response_body, context: context)

      assert length(response.context.messages) == 2
      assert Enum.at(response.context.messages, 0).role == :user
      assert Enum.at(response.context.messages, 1).role == :assistant
    end

    test "validates nested schemas with string keys converted to atoms" do
      result_schema =
        {:map,
         [
           id: [type: :pos_integer, required: true],
           reasoning: [type: :string, required: true],
           tags: [type: {:list, {:in, ~w[IT transport]}}, required: true]
         ]}

      schema = [
        results: [type: {:list, result_schema}, required: true]
      ]

      {:ok, compiled_schema} = ReqLLM.Schema.compile(schema)

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5",
        "output_text" =>
          ~s({"results": [{"id": 1, "reasoning": "Transport job", "tags": ["transport"]}]}),
        "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
      }

      msg = %ReqLLM.Message{
        role: :user,
        content: [%ReqLLM.Message.ContentPart{type: :text, text: "Tag these jobs"}]
      }

      context = %ReqLLM.Context{messages: [msg]}

      assert {:ok, %ReqLLM.Response{} = response} =
               decode_object_response(response_body, %{
                 context: context,
                 compiled_schema: compiled_schema
               })

      assert response.object != nil

      assert response.object["results"] == [
               %{"id" => 1, "reasoning" => "Transport job", "tags" => ["transport"]}
             ]

      assert response.provider_meta[:object_parse_error] == nil
    end

    test "extracts structured output from tool call when text is empty (gpt-5.4 style)" do
      schema = [name: [type: :string, required: true]]
      {:ok, compiled_schema} = ReqLLM.Schema.compile(schema)

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_abc",
            "name" => "structured_output",
            "arguments" => ~s({"name": "Alice"})
          }
        ],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
      }

      assert {:ok, %ReqLLM.Response{} = response} =
               decode_object_response(response_body, %{compiled_schema: compiled_schema})

      assert response.object == %{"name" => "Alice"}
      assert response.provider_meta[:object_parse_error] == nil
    end

    test "validates structured output from tool calls against the compiled schema" do
      schema = [name: [type: :string, required: true], age: [type: :integer, required: true]]
      {:ok, compiled_schema} = ReqLLM.Schema.compile(schema)

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_abc",
            "name" => "structured_output",
            "arguments" => ~s({"name": "Alice"})
          }
        ],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
      }

      assert {:ok, %ReqLLM.Response{} = response} =
               decode_object_response(response_body, %{compiled_schema: compiled_schema})

      assert response.object == nil
      assert response.provider_meta[:object_parse_error] == :validation_failed
    end

    test "respects json_repair option for structured output tool calls" do
      schema = [name: [type: :string, required: true]]
      {:ok, compiled_schema} = ReqLLM.Schema.compile(schema)

      response_body = %{
        "id" => "resp_123",
        "model" => "gpt-5.4",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_abc",
            "name" => "structured_output",
            "arguments" => ~s({"name":"Alice",})
          }
        ],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
      }

      assert {:ok, %ReqLLM.Response{} = response} =
               decode_object_response(response_body, %{
                 compiled_schema: compiled_schema,
                 json_repair: false
               })

      assert response.object == nil
      assert response.provider_meta[:object_parse_error] == :invalid_json
    end
  end

  defp decode_object_response(response_body, options) do
    req =
      Request.new(
        method: :post,
        url: "https://api.openai.com/v1/responses",
        headers: [],
        options: Map.merge(%{id: "gpt-5", operation: :object}, options)
      )

    resp = HTTPResponse.new(status: 200, headers: [], body: response_body)
    ResponsesAPI.decode_response(req, resp)
  end

  test "phase replay selects visible text across native and serialized content" do
    alias ReqLLM.Message.ContentPart
    alias ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder

    parts = [
      ContentPart.text("first"),
      %{type: :text, text: "second"},
      %{"type" => "output_text", "content" => "third"},
      %{"type" => "text", "text" => ""},
      %{"type" => "image"}
    ]

    normalized = ResponseDecoder.normalize_phase_item_content(parts)
    assert Enum.map(normalized, & &1["text"]) == ["first", "second", "third"]
    assert ResponseDecoder.message_item_text(%{content: normalized}) == "firstsecondthird"
    assert ResponseDecoder.message_item_text(nil) == ""
    assert ResponseDecoder.normalize_phase_item_content(nil) == []
    item = %{type: "code_interpreter_call", id: "ci"}

    assert ResponseDecoder.extract_code_interpreter_items([item, %{"type" => "message"}]) == [
             item
           ]

    assert ResponseDecoder.extract_assistant_phase_metadata(nil) == %{}
    assert ResponseDecoder.extract_code_interpreter_items(nil) == []
    assert ResponseDecoder.extract_annotations_from_segments(nil) == []
    assert ResponseDecoder.extract_refusals_from_segments(nil) == []
  end
end

defmodule ReqLLM.Providers.OpenRouterReasoningDetailsTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenRouter, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.OpenRouter

  describe "reasoning_details support" do
    test "extracts reasoning_details as ReasoningDetails structs from non-streaming response" do
      body = recorded_reasoning_body()

      req = Req.new()

      resp = %Req.Response{
        status: 200,
        body: body
      }

      {^req, decoded_resp} = OpenRouter.decode_response({req, resp})

      response = decoded_resp.body

      assert response.message.reasoning_details != nil
      assert is_list(response.message.reasoning_details)
      refute Enum.empty?(response.message.reasoning_details)

      [first_detail | _] = response.message.reasoning_details
      assert %ReqLLM.Message.ReasoningDetails{} = first_detail
      assert first_detail.provider == :openrouter
      assert first_detail.format == "unknown"
      assert first_detail.provider_data == %{"type" => "reasoning.text"}
      assert is_binary(first_detail.text)
      assert String.contains?(first_detail.text, "Recalling Multiplication")
    end

    test "reasoning_details is nil for non-reasoning responses" do
      req = Req.new()

      resp = %Req.Response{
        status: 200,
        body: %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => "Hello world"
              },
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{
            "prompt_tokens" => 10,
            "completion_tokens" => 2,
            "total_tokens" => 12
          }
        }
      }

      {^req, decoded_resp} = OpenRouter.decode_response({req, resp})

      # Should be nil for non-reasoning models
      response = decoded_resp.body
      assert response.message.reasoning_details == nil
    end

    test "encodes ReasoningDetails structs in subsequent requests" do
      message_with_reasoning = %ReqLLM.Message{
        role: :assistant,
        content: [
          ReqLLM.Message.ContentPart.text("The answer is 84")
        ],
        reasoning_details: [
          %ReqLLM.Message.ReasoningDetails{
            text: "Let me break down 12 * 7...",
            provider: :openrouter,
            format: "google-gemini-v1",
            index: 0,
            provider_data: %{"type" => "reasoning.text"}
          }
        ]
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          },
          message_with_reasoning,
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("Now multiply by 2")]
          }
        ]
      }

      mock_request = %Req.Request{
        options: [
          context: context,
          model: "google/gemini-2.5-flash",
          stream: false
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded_body = ReqLLM.Test.Helpers.json_body(updated_request)

      messages = decoded_body["messages"]
      assistant_message = Enum.find(messages, fn msg -> msg["role"] == "assistant" end)

      assert assistant_message != nil
      assert assistant_message["reasoning_details"] != nil
      assert is_list(assistant_message["reasoning_details"])
      assert length(assistant_message["reasoning_details"]) == 1

      [detail] = assistant_message["reasoning_details"]
      assert detail["type"] == "reasoning.text"
      assert detail["format"] == "google-gemini-v1"
      assert detail["text"] == "Let me break down 12 * 7..."
    end

    test "sends no message metadata for a tool result built from a map" do
      context =
        Context.new([
          Context.user("Find the patient"),
          %ReqLLM.Message{
            role: :assistant,
            content: [],
            tool_calls: [
              %ReqLLM.ToolCall{
                id: "call_1",
                type: "function",
                function: %{name: "identify_patient", arguments: ~s({"name":"Ana"})}
              }
            ],
            reasoning_details: [
              %ReqLLM.Message.ReasoningDetails{
                text: "I should look the patient up.",
                provider: :openrouter,
                format: "unknown",
                index: 0,
                provider_data: %{"type" => "reasoning.text"}
              }
            ]
          },
          Context.tool_result("call_1", "identify_patient", %{found: false, patients: []})
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: "z-ai/glm-4.6",
          stream: false,
          openrouter_provider: %{only: ["z-ai"], allow_fallbacks: false}
        ]
      }

      decoded = mock_request |> OpenRouter.encode_body() |> ReqLLM.Test.Helpers.json_body()

      refute Enum.any?(decoded["messages"], &Map.has_key?(&1, "metadata"))

      [_user, assistant_message, tool_message] = decoded["messages"]

      assert [%{"text" => "I should look the patient up."}] =
               assistant_message["reasoning_details"]

      assert %{"role" => "tool", "tool_call_id" => "call_1", "name" => "identify_patient"} =
               tool_message

      assert Jason.decode!(tool_message["content"]) == %{"found" => false, "patients" => []}
    end

    test "reasoning_details preserved in full round-trip" do
      # This is the key integration test: decode -> encode -> verify preservation

      # Step 1: Decode a response with reasoning_details
      body = recorded_reasoning_body()

      req = Req.new()
      resp = %Req.Response{status: 200, body: body}

      {^req, decoded_resp} = OpenRouter.decode_response({req, resp})
      first_response = decoded_resp.body

      # Step 2: Use the decoded message in a new context
      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          },
          first_response.message,
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("Double it")]
          }
        ]
      }

      # Step 3: Encode a new request with this context
      mock_request = %Req.Request{
        options: [
          context: context,
          model: "google/gemini-2.5-flash",
          stream: false
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded_body = ReqLLM.Test.Helpers.json_body(updated_request)

      # Step 4: Verify reasoning_details was preserved exactly
      messages = decoded_body["messages"]
      assistant_message = Enum.find(messages, fn msg -> msg["role"] == "assistant" end)

      assert assistant_message["reasoning_details"] != nil

      original_details =
        body["choices"]
        |> List.first()
        |> get_in(["message", "reasoning_details"])

      [encoded_detail] = assistant_message["reasoning_details"]
      [original_detail] = original_details

      assert encoded_detail["type"] == original_detail["type"]
      assert encoded_detail["format"] == original_detail["format"]
      assert encoded_detail["index"] == original_detail["index"]
      assert encoded_detail["text"] == original_detail["text"]
    end

    test "empty reasoning_details array not encoded (cleaner wire format)" do
      message = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text("Hello")],
        reasoning_details: []
      }

      context = %ReqLLM.Context{messages: [message]}

      mock_request = %Req.Request{
        options: [context: context, model: "openai/gpt-4", stream: false]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded_body = ReqLLM.Test.Helpers.json_body(updated_request)

      # Empty array should not be included (cleaner)
      assistant_message = List.first(decoded_body["messages"])
      refute Map.has_key?(assistant_message, "reasoning_details")
    end

    test "reasoning_details validation rejects malformed data" do
      req = Req.new()

      # Malformed: reasoning_details is not a list of maps
      resp = %Req.Response{
        status: 200,
        body: %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => "Answer",
                "reasoning_details" => ["not", "maps"]
              },
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
        }
      }

      {^req, decoded_resp} = OpenRouter.decode_response({req, resp})

      # Should return nil for malformed data (defensive)
      response = decoded_resp.body
      assert response.message.reasoning_details == nil
    end

    test "reasoning_details attached to last context message, not duplicated" do
      body = recorded_reasoning_body()

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          }
        ]
      }

      req = %Req.Request{
        options: [context: context, model: "google/gemini-2.5-flash", stream: false]
      }

      resp = %Req.Response{status: 200, body: body}

      {^req, decoded_resp} = OpenRouter.decode_response({req, resp})
      response = decoded_resp.body

      assert %ReqLLM.Message{reasoning_details: details} = response.message
      assert is_list(details) and details != []

      assert %ReqLLM.Context{messages: msgs} = response.context
      assert length(msgs) == 2

      [user_msg, assistant_msg] = msgs
      assert user_msg.role == :user
      assert assistant_msg.role == :assistant
      assert assistant_msg.reasoning_details == details
    end

    test "skips non-OpenRouter reasoning details with warning during encoding" do
      import ExUnit.CaptureLog

      message_with_foreign_reasoning = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text("The answer is 84")],
        reasoning_details: [
          %ReqLLM.Message.ReasoningDetails{
            text: "Anthropic thinking content",
            provider: :anthropic,
            format: "anthropic-thinking-v1",
            index: 0,
            provider_data: %{"type" => "thinking"}
          }
        ]
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          },
          message_with_foreign_reasoning
        ]
      }

      mock_request = %Req.Request{
        options: [context: context, model: "openai/gpt-4", stream: false]
      }

      log =
        capture_log(fn ->
          updated_request = OpenRouter.encode_body(mock_request)
          decoded_body = ReqLLM.Test.Helpers.json_body(updated_request)

          assistant_message =
            Enum.find(decoded_body["messages"], fn msg -> msg["role"] == "assistant" end)

          refute Map.has_key?(assistant_message, "reasoning_details")
        end)

      assert log =~ "Skipping non-OpenRouter reasoning detail from provider:"
      assert log =~ "anthropic"
    end

    test "encodes ReasoningDetails with signature and provider data fields" do
      message_with_signature = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text("The answer")],
        reasoning_details: [
          %ReqLLM.Message.ReasoningDetails{
            text: "Reasoning text",
            signature: "encrypted-sig-token",
            encrypted?: true,
            provider: :openrouter,
            format: "google-gemini-v1",
            index: 0,
            provider_data: %{"type" => "reasoning.text", "id" => "rs_123"}
          }
        ]
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("Question")]
          },
          message_with_signature
        ]
      }

      mock_request = %Req.Request{
        options: [context: context, model: "google/gemini-2.5-flash", stream: false]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded_body = ReqLLM.Test.Helpers.json_body(updated_request)

      assistant_message =
        Enum.find(decoded_body["messages"], fn msg -> msg["role"] == "assistant" end)

      [detail] = assistant_message["reasoning_details"]
      assert detail["id"] == "rs_123"
      assert detail["signature"] == "encrypted-sig-token"
      assert detail["signature_encrypted"] == true
      assert detail["text"] == "Reasoning text"
    end
  end

  defp recorded_reasoning_body do
    "openrouter:google/gemini-2.5-flash"
    |> ReqLLM.Test.FixturePath.file("reasoning_basic")
    |> ReqLLM.Test.VCR.load!()
    |> ReqLLM.Test.VCR.replay_response_body()
  end
end

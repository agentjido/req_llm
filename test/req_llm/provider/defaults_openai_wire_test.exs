defmodule ReqLLM.Provider.DefaultsOpenAIWireTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.StreamChunk

  @model %LLMDB.Model{provider: :openai, id: "gpt-4"}

  defp decode_message(message, extra \\ %{}) do
    data = %{
      "id" => "chatcmpl-wire",
      "choices" => [Map.merge(%{"message" => message, "finish_reason" => "stop"}, extra)]
    }

    {:ok, response} = Defaults.decode_response_body_openai_format(data, @model)
    response
  end

  defp encode(message, opts \\ []) do
    %{messages: [encoded]} =
      Defaults.encode_context_to_openai_format(Context.new([message]), "gpt-4", opts)

    encoded
  end

  describe "decode_response_body_openai_format/2 content" do
    test "decodes string image urls and skips unknown content parts" do
      response =
        decode_message(%{
          "role" => "assistant",
          "content" => [
            %{"type" => "text", "text" => "See image"},
            %{"type" => "image_url", "image_url" => "https://example.com/a.png"},
            %{"type" => "input_audio", "input_audio" => %{"data" => "x"}}
          ]
        })

      assert [
               %ContentPart{type: :text, text: "See image"},
               %ContentPart{type: :image_url, url: "https://example.com/a.png"}
             ] = response.message.content
    end

    test "decodes thinking parts from text maps and plain strings and drops empty entries" do
      response =
        decode_message(%{
          "role" => "assistant",
          "content" => [
            %{"type" => "thinking", "thinking" => [%{"text" => "first"}, "second", "", 3]},
            %{"type" => "thinking", "thinking" => %{"unexpected" => true}},
            %{"type" => "text", "text" => "Answer"}
          ]
        })

      assert ReqLLM.Response.thinking(response) == "firstsecond"
      assert ReqLLM.Response.text(response) == "Answer"
    end

    test "drops tool calls that have no function payload" do
      response =
        decode_message(%{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{"id" => "call_bad", "type" => "function"},
            %{
              "id" => "call_ok",
              "type" => "function",
              "function" => %{"name" => "lookup", "arguments" => "{}"}
            }
          ]
        })

      assert Enum.map(ReqLLM.Response.tool_calls(response), & &1.id) == ["call_ok"]
    end

    test "returns an empty message when the message is null" do
      response = decode_message(nil)

      assert response.message.content == []
      assert response.message.tool_calls == nil
    end

    test "maps max_tokens and max_output_tokens finish reasons to :length" do
      for reason <- ["max_tokens", "max_output_tokens"] do
        response =
          decode_message(%{"role" => "assistant", "content" => "cut"}, %{
            "finish_reason" => reason
          })

        assert response.finish_reason == :length
      end
    end

    test "reports no inferred reasoning tokens when choices is not a list" do
      data = %{
        "id" => "chatcmpl-wire",
        "choices" => %{},
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 4, "total_tokens" => 7}
      }

      assert {:ok, response} = Defaults.decode_response_body_openai_format(data, @model)
      assert response.usage.reasoning_tokens == 0
      assert response.usage.output_tokens == 4
    end
  end

  describe "default_decode_stream_event/2 tool call deltas" do
    test "ignores tool call deltas without a usable function name" do
      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{"type" => "function", "function" => %{"name" => nil}},
                  %{"type" => "function", "function" => %{}},
                  %{"unexpected" => true}
                ]
              }
            }
          ]
        }
      }

      refute Enum.any?(Defaults.default_decode_stream_event(event, @model), fn
               %StreamChunk{type: :tool_call} -> true
               _ -> false
             end)
    end
  end

  describe "encode_context_to_openai_format/3" do
    test "omits an empty tool_calls list" do
      encoded =
        encode(%Message{role: :assistant, content: [ContentPart.text("Hi")], tool_calls: []})

      assert encoded == %{role: "assistant", content: "Hi"}
    end

    test "includes the media type of image url parts" do
      part = %{ContentPart.image_url("https://example.com/a.png") | media_type: "image/png"}

      assert encode(Context.user([part])).content == [
               %{
                 type: "image_url",
                 image_url: %{url: "https://example.com/a.png", media_type: "image/png"}
               }
             ]
    end

    test "drops content parts the OpenAI format cannot express" do
      parts = [ContentPart.text("Kept"), %ContentPart{type: :tool_result}]

      assert encode(Context.user(parts)).content == "Kept"
    end

    test "drops reasoning details that are not a list or not normalized structs" do
      detail = %ReasoningDetails{
        text: "step",
        provider: :openai,
        format: "openai-chat-v1",
        index: 0,
        encrypted?: false
      }

      message = %Message{
        role: :assistant,
        content: [ContentPart.text("Done")],
        reasoning_details: [detail, %{"raw" => true}]
      }

      encoded = encode(message, encode_reasoning_details?: true)
      assert [encoded_detail] = encoded.reasoning_details
      assert encoded_detail == ReasoningDetails.to_openai_compatible(detail)

      refute Map.has_key?(encode(%{message | reasoning_details: %{}}), :reasoning_details)
    end
  end
end

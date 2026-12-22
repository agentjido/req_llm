defmodule ReqLLM.Providers.Anthropic.ContextEncodingTest do
  @moduledoc """
  Tests edge cases of Anthropic Messages API context encoding: model names,
  blank system content, tool results, reasoning replay and file references.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Providers.Anthropic.Context, as: AnthropicContext

  describe "model name" do
    test "accepts a model ID string and falls back to unknown" do
      context = Context.new([Context.user("Hi")])

      assert AnthropicContext.encode_request(context, "claude-haiku-4-5").model ==
               "claude-haiku-4-5"

      assert AnthropicContext.encode_request(context, %{}).model == "unknown"
    end
  end

  describe "system messages" do
    test "drops blank system messages and blank system text parts" do
      context =
        Context.new([
          %Message{role: :system, content: "   "},
          %Message{role: :system, content: [ContentPart.text(""), ContentPart.text("  \n")]},
          Context.user("Hi")
        ])

      refute Map.has_key?(AnthropicContext.encode_request(context, "m"), :system)
    end

    test "keeps the non-blank parts of a system message" do
      context =
        Context.new([
          %Message{
            role: :system,
            content: [ContentPart.text(" "), ContentPart.text("Be brief.")]
          },
          Context.user("Hi")
        ])

      assert AnthropicContext.encode_request(context, "m").system == "Be brief."
    end

    test "keeps a string system message alongside a multi-part one" do
      context =
        Context.new([
          %Message{role: :system, content: "First."},
          Context.system("Second."),
          Context.user("Hi")
        ])

      assert AnthropicContext.encode_request(context, "m").system == [
               %{type: "text", text: "First."},
               %{type: "text", text: "Second."}
             ]
    end
  end

  describe "user content" do
    test "skips empty text parts" do
      context = Context.new([Context.user([ContentPart.text(""), ContentPart.text("Hello")])])

      assert [%{role: "user", content: "Hello"}] =
               AnthropicContext.encode_request(context, "m").messages
    end

    test "sends an uploaded file without a media type as a document" do
      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize."),
            %ContentPart{type: :file, file_id: "file_1"}
          ])
        ])

      assert [%{content: [_text, file_block]}] =
               AnthropicContext.encode_request(context, "m").messages

      assert file_block == %{type: "document", source: %{type: "file", file_id: "file_1"}}
    end

    test "does not merge tool results into a following user message" do
      context =
        Context.new([
          Context.assistant("", tool_calls: [{"lookup", %{}, id: "toolu_1"}]),
          Context.tool_result("toolu_1", "found"),
          Context.user([ContentPart.text("Thanks"), ContentPart.text("Next?")])
        ])

      assert [_assistant, tool_turn, user_turn] =
               AnthropicContext.encode_request(context, "m").messages

      assert [%{type: "tool_result", tool_use_id: "toolu_1"}] = tool_turn.content

      assert user_turn.content == [
               %{type: "text", text: "Thanks"},
               %{type: "text", text: "Next?"}
             ]
    end
  end

  describe "tool results" do
    test "encodes structured output when the message has no content" do
      for {output, expected} <- [
            {%{"temp" => 72}, ~s({"temp":72})},
            {[1, 2], "[1,2]"},
            {"plain", "plain"},
            {42, "42"},
            {nil, ""}
          ] do
        message = %Message{
          role: :tool,
          tool_call_id: "toolu_1",
          content: [],
          metadata: %{tool_output: output}
        }

        assert [%{role: "user", content: [block]}] =
                 AnthropicContext.encode_request(Context.new([message]), "m").messages

        assert block == %{type: "tool_result", tool_use_id: "toolu_1", content: expected}
      end
    end
  end

  describe "assistant tool calls" do
    test "encodes map tool calls with JSON, map and nil arguments" do
      calls = [
        %{"id" => "toolu_a", "name" => "a", "arguments" => ~s({"x":1})},
        %{id: "toolu_b", name: "b", arguments: %{"y" => 2}},
        %{id: "toolu_c", name: "c", arguments: nil}
      ]

      message = %Message{role: :assistant, content: [], tool_calls: calls}

      assert [%{role: "assistant", content: blocks}] =
               AnthropicContext.encode_request(Context.new([message]), "m").messages

      assert blocks == [
               %{type: "tool_use", id: "toolu_a", name: "a", input: %{"x" => 1}},
               %{type: "tool_use", id: "toolu_b", name: "b", input: %{"y" => 2}},
               %{type: "tool_use", id: "toolu_c", name: "c", input: %{}}
             ]
    end
  end

  describe "reasoning replay" do
    test "puts thinking before string content" do
      message = %Message{
        role: :assistant,
        content: "The answer is 4.",
        reasoning_details: [anthropic_detail("2 + 2 = 4", "sig_1")]
      }

      assert [%{content: blocks}] =
               AnthropicContext.encode_request(Context.new([message]), "m").messages

      assert blocks == [
               %{type: "thinking", thinking: "2 + 2 = 4", signature: "sig_1"},
               %{type: "text", text: "The answer is 4."}
             ]
    end

    test "falls back to the thinking text when encrypted details carry no data" do
      detail = %{anthropic_detail("hidden", "sig_2") | encrypted?: true, provider_data: nil}
      message = %Message{role: :assistant, content: [], reasoning_details: [detail]}

      assert [%{content: [block]}] =
               AnthropicContext.encode_request(Context.new([message]), "m").messages

      assert block == %{type: "thinking", thinking: "hidden", signature: "sig_2"}
    end

    test "skips reasoning entries that are not ReasoningDetails" do
      message = %Message{
        role: :assistant,
        content: [ContentPart.text("Done")],
        reasoning_details: [%{index: 0, text: "raw"}, anthropic_detail("kept", "sig_3")]
      }

      assert [%{content: blocks}] =
               AnthropicContext.encode_request(Context.new([message]), "m").messages

      assert blocks == [
               %{type: "thinking", thinking: "kept", signature: "sig_3"},
               %{type: "text", text: "Done"}
             ]
    end

    test "replays redacted thinking parts with atom metadata" do
      message = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: nil, metadata: %{redacted: true, data: "opaque"}},
          ContentPart.text("Ok")
        ]
      }

      assert [%{content: blocks}] =
               AnthropicContext.encode_request(Context.new([message]), "m").messages

      assert blocks == [%{type: "redacted_thinking", data: "opaque"}, %{type: "text", text: "Ok"}]
    end
  end

  defp anthropic_detail(text, signature) do
    %ReasoningDetails{
      text: text,
      signature: signature,
      encrypted?: false,
      provider: :anthropic,
      format: "anthropic-thinking-v1",
      index: 1,
      provider_data: %{}
    }
  end
end

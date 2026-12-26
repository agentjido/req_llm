defmodule ReqLLM.MessageTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails

  describe "struct creation and validation" do
    test "valid?/1 returns true for valid messages" do
      message = %Message{role: :user, content: []}
      assert Message.valid?(message)

      message_with_content = %Message{
        role: :assistant,
        content: [ContentPart.text("Hello")]
      }

      assert Message.valid?(message_with_content)
    end

    test "valid?/1 returns false for invalid content" do
      invalid_message = %{role: :user, content: "not a list"}
      refute Message.valid?(invalid_message)

      refute Message.valid?(nil)
      refute Message.valid?(%{})
    end
  end

  describe "edge cases" do
    test "nil values in optional fields are valid" do
      message = %Message{
        role: :user,
        content: [ContentPart.text("Test")],
        name: nil,
        tool_call_id: nil,
        tool_calls: nil
      }

      assert Message.valid?(message)
    end
  end

  describe "Inspect implementation" do
    test "inspects message with multiple content types" do
      message = %Message{
        role: :assistant,
        content: [
          ContentPart.text("Here's info:"),
          ContentPart.image_url("http://example.com/pic.jpg"),
          ContentPart.thinking("I think this works")
        ]
      }

      output = inspect(message)
      assert output =~ "#Message<"
      assert output =~ "assistant"
      assert output =~ "text,image_url,thinking"
    end

    test "inspect handles all content part types" do
      content_types = [
        ContentPart.text("text"),
        ContentPart.image_url("http://example.com/img.jpg"),
        ContentPart.video_url("http://example.com/clip.mp4"),
        ContentPart.image(<<1, 2, 3>>, "image/png"),
        ContentPart.file("data", "file.txt", "text/plain"),
        ContentPart.thinking("thinking")
      ]

      message = %Message{role: :user, content: content_types}
      output = inspect(message)

      assert output =~ "text,image_url,video_url,image,file,thinking"
    end
  end

  describe "serialization" do
    test "round-trip JSON encoding/decoding maintains structure" do
      message = %Message{
        role: :assistant,
        content: [
          ContentPart.text("Hello"),
          ContentPart.image_url("https://example.com/pic.jpg")
        ],
        tool_calls: [%{id: "call_1", name: "search"}],
        metadata: %{priority: "high"}
      }

      json = Jason.encode!(message)
      decoded = Jason.decode!(json, keys: :atoms)

      assert String.to_atom(decoded.role) == :assistant
      assert length(decoded.content) == 2
      assert decoded.metadata.priority == "high"
    end
  end

  describe "ReasoningDetails" do
    test "JSON encodes correctly" do
      detail = %ReasoningDetails{
        text: "reasoning",
        signature: "sig123",
        encrypted?: true,
        provider: :openai,
        format: "openai-reasoning-v1",
        index: 1,
        provider_data: %{"extra" => "field"}
      }

      json = Jason.encode!(detail)
      decoded = Jason.decode!(json)

      assert decoded["text"] == "reasoning"
      assert decoded["signature"] == "sig123"
      assert decoded["encrypted?"] == true
      assert decoded["provider"] == "openai"
      assert decoded["format"] == "openai-reasoning-v1"
      assert decoded["index"] == 1
      assert decoded["provider_data"] == %{"extra" => "field"}
    end
  end
end

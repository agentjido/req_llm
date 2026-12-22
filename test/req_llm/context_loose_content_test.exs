defmodule ReqLLM.ContextLooseContentTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart

  defp normalize_parts(parts) do
    {:ok, %Context{messages: [message]}} =
      Context.normalize(%{role: :user, content: parts}, validate: false)

    message.content
  end

  describe "normalize/2 list handling" do
    test "returns the first conversion error from the last list item" do
      assert {:error, %ReqLLM.Error.Invalid.Role{role: "robot"}} =
               Context.normalize(["Hello", %{role: "robot", content: "beep"}])
    end

    test "stops at an invalid item in the middle of a list" do
      assert {:error, :invalid_prompt} = Context.normalize(["Hello", 42, "Bye"])
    end

    test "keeps reasoning_details on atom-role loose maps" do
      details = [%{"type" => "reasoning.text", "text" => "step"}]

      {:ok, %Context{messages: [message]}} =
        Context.normalize(%{role: :assistant, content: "Hi", reasoning_details: details})

      assert message.reasoning_details == details
    end

    test "flattens nested lists that expand to several messages" do
      {:ok, context} = Context.normalize(["First", ["Second", "Third"]])

      assert Enum.map(context.messages, &hd(&1.content).text) == ["First", "Second", "Third"]
      assert Enum.all?(context.messages, &(&1.role == :user))
    end

    test "returns the validation error when validation is enabled" do
      message = %Message{role: :tool, content: [], tool_call_id: nil}

      assert Context.normalize([message]) == {:error, "Tool message requires tool_call_id"}
      assert {:ok, %Context{messages: [^message]}} = Context.normalize([message], validate: false)
    end

    test "ignores a system_prompt that is not a string" do
      {:ok, context} = Context.normalize("Hello", system_prompt: :helpful)

      assert Enum.map(context.messages, & &1.role) == [:user]
    end
  end

  describe "normalize/2 string role loose maps" do
    test "accepts a system message with a content part list" do
      {:ok, %Context{messages: [message]}} =
        Context.normalize(%{role: "system", content: [%{"type" => "text", "text" => "Rules"}]})

      assert %Message{role: :system, content: [%ContentPart{type: :text, text: "Rules"}]} =
               message
    end

    test "rejects an unknown role with list content" do
      assert {:error, %ReqLLM.Error.Invalid.Role{role: "narrator"}} =
               Context.normalize(%{"role" => "narrator", "content" => []})
    end
  end

  describe "string-keyed content parts" do
    test "drops url parts without a url and unknown part types" do
      parts = [
        %{"type" => "image_url", "image_url" => %{}},
        %{"type" => "video_url", "url" => ""},
        %{"type" => "file"},
        %{"type" => "audio", "data" => "x"},
        %{"type" => "text", "text" => "kept"}
      ]

      assert [%ContentPart{type: :text, text: "kept"}] = normalize_parts(parts)
    end

    test "reads nested url and media type from the url object" do
      parts = [
        %{
          "type" => "image_url",
          "image_url" => %{"url" => "https://x/i.png", "media_type" => "image/png"}
        }
      ]

      assert [%ContentPart{type: :image_url, url: "https://x/i.png", media_type: "image/png"}] =
               normalize_parts(parts)
    end
  end

  describe "atom-keyed content parts" do
    test "converts text and thinking parts and drops empty ones" do
      parts = [
        %{type: :text, text: "Hello"},
        %{type: :text, text: ""},
        %{type: :thinking, thinking: "Pondering"},
        %{type: :thinking, text: "More"},
        %{type: :thinking}
      ]

      assert [
               %ContentPart{type: :text, text: "Hello"},
               %ContentPart{type: :thinking, text: "Pondering"},
               %ContentPart{type: :thinking, text: "More"}
             ] = normalize_parts(parts)
    end

    test "converts image and video urls from flat or nested fields with metadata" do
      parts = [
        %{type: :image_url, url: "https://x/a.png", metadata: %{detail: "high"}},
        %{type: :video_url, video_url: %{url: "https://x/v.mp4", media_type: "video/mp4"}},
        %{type: :image_url, image_url: %{}},
        %{type: :video_url}
      ]

      assert [
               %ContentPart{
                 type: :image_url,
                 url: "https://x/a.png",
                 metadata: %{detail: "high"},
                 media_type: nil
               },
               %ContentPart{type: :video_url, url: "https://x/v.mp4", media_type: "video/mp4"}
             ] = normalize_parts(parts)
    end

    test "converts file id parts with nested filename and media type" do
      parts = [
        %{type: :file, file: %{file_id: "file_1", filename: "a.pdf", media_type: "text/plain"}},
        %{type: :file_id, file_id: "file_2"}
      ]

      assert [first, second] = normalize_parts(parts)
      assert %ContentPart{type: :file, file_id: "file_1", filename: "a.pdf"} = first
      assert first.media_type == "text/plain"
      assert %ContentPart{type: :file, file_id: "file_2", filename: nil} = second
      assert second.media_type == "application/pdf"
    end

    test "decodes inline file data with the documented media type fallbacks" do
      encoded = Base.encode64("hello")

      parts = [
        %{type: :file, file_data: "data:text/plain;base64,#{encoded}", filename: "a.txt"},
        %{type: :file, file_data: "data:;base64,#{encoded}", media_type: "text/csv"},
        %{type: :file, file_data: "data:;base64,#{encoded}"},
        %{type: :document, document: %{file_data: "raw bytes"}},
        %{type: :file, file_data: "raw bytes", media_type: "application/json"}
      ]

      assert [plain, csv, unknown, raw, json] = normalize_parts(parts)

      assert {plain.data, plain.media_type, plain.filename} == {"hello", "text/plain", "a.txt"}
      assert {csv.data, csv.media_type, csv.filename} == {"hello", "text/csv", "file"}
      assert {unknown.data, unknown.media_type} == {"hello", "application/octet-stream"}
      assert {raw.data, raw.media_type} == {"raw bytes", "application/octet-stream"}
      assert {json.data, json.media_type} == {"raw bytes", "application/json"}
    end

    test "drops file parts whose data is missing, not binary, or malformed" do
      parts = [
        %{type: :image},
        %{type: :file, file_data: 123},
        %{type: :file, file_data: "data:text/plain;base64,!!!"},
        %{type: :file, file_data: "data:text/plain,not-base64"},
        %{type: :audio, data: "x"},
        "loose string",
        %{text: "no type"}
      ]

      assert normalize_parts(parts) == []
    end

    test "copies title, context and citations into file metadata without overriding it" do
      parts = [
        %{
          type: :document,
          file_data: "raw",
          metadata: %{title: "Kept"},
          title: "Ignored",
          context: "Quarterly report",
          citations: %{enabled: true}
        }
      ]

      assert [%ContentPart{metadata: metadata}] = normalize_parts(parts)

      assert metadata == %{
               title: "Kept",
               context: "Quarterly report",
               citations: %{enabled: true}
             }
    end
  end
end

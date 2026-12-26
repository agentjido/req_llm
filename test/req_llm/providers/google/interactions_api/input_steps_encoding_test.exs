defmodule ReqLLM.Providers.Google.InteractionsAPI.InputStepsEncodingTest do
  @moduledoc """
  Interactions API `input` encoding for user content, media parts, assistant history and tool results.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google
  alias ReqLLM.ToolCall

  @model_id "google:gemini-4-hydrogen"
  @api_key "test-google-key"

  describe "single user input" do
    test "empty content and all-empty text parts are sent as an empty string" do
      contents = [
        {"empty content list", []},
        {"empty and nil text parts",
         [%ContentPart{type: :text, text: ""}, %ContentPart{type: :text, text: nil}]}
      ]

      for {label, content} <- contents do
        assert body([%Message{role: :user, content: content}])["input"] == "",
               "expected an empty string input for #{label}"
      end
    end
  end

  describe "media parts" do
    test "file URLs infer their block type from the URL or explicit metadata" do
      message =
        Context.user([
          %ContentPart{type: :file, url: "https://x.test/talk.mp3"},
          %ContentPart{type: :file, url: "https://x.test/clip", media_type: "video/webm"},
          %ContentPart{type: :file, url: "https://x.test/blob"},
          %ContentPart{
            type: :file,
            url: "https://x.test/scan",
            metadata: %{interactions_type: "image", mime_type: "image/tiff"}
          },
          %ContentPart{type: :file, url: "data:;base64,SGk="}
        ])

      assert body([message])["input"] == [
               %{
                 "type" => "audio",
                 "uri" => "https://x.test/talk.mp3",
                 "mime_type" => "audio/mpeg"
               },
               %{"type" => "video", "uri" => "https://x.test/clip", "mime_type" => "video/webm"},
               %{"type" => "document", "uri" => "https://x.test/blob"},
               %{"type" => "image", "uri" => "https://x.test/scan", "mime_type" => "image/tiff"},
               %{"type" => "document", "data" => "SGk=", "mime_type" => "text/plain"}
             ]
    end

    test "image and video URLs classify by inferred mime type and keep resolution" do
      message =
        Context.user([
          ContentPart.image_url("https://x.test/song.wav"),
          ContentPart.image_url("https://x.test/paper.pdf"),
          ContentPart.video_url("https://x.test/movie.mp4"),
          ContentPart.image_url("https://x.test/notes.txt"),
          ContentPart.image_url("https://x.test/", %{resolution: :high})
        ])

      assert body([message])["input"] == [
               %{
                 "type" => "audio",
                 "uri" => "https://x.test/song.wav",
                 "mime_type" => "audio/wav"
               },
               %{
                 "type" => "document",
                 "uri" => "https://x.test/paper.pdf",
                 "mime_type" => "application/pdf"
               },
               %{
                 "type" => "video",
                 "uri" => "https://x.test/movie.mp4",
                 "mime_type" => "video/mp4"
               },
               %{"type" => "image", "uri" => "https://x.test/notes.txt"},
               %{"type" => "image", "uri" => "https://x.test/", "resolution" => "high"}
             ]
    end

    test "inline files with an unknown media type are sent as documents" do
      message =
        Context.user([%ContentPart{type: :file, data: "zip", media_type: "application/zip"}])

      assert body([message])["input"] == [
               %{
                 "type" => "document",
                 "data" => Base.encode64("zip"),
                 "mime_type" => "application/zip"
               }
             ]
    end

    test "rejects malformed data URIs and unsupported part types" do
      assert_raise Parameter, ~r/Malformed data URI/, fn ->
        body([Context.user([%ContentPart{type: :file, url: "data:image/png;base64"}])])
      end

      assert_raise Parameter,
                   ~r/Unsupported ContentPart type for Interactions API: :thinking/,
                   fn ->
                     body([Context.user([ContentPart.thinking("hidden")])])
                   end
    end
  end

  describe "assistant history" do
    test "assistant content without usable parts is replayed as an empty model_output" do
      messages = [
        Context.user("Hi"),
        %Message{
          role: :assistant,
          content: [
            %ContentPart{type: :text, text: nil},
            %ContentPart{type: :text, text: ""},
            %ContentPart{type: :provider_block, data: "opaque"}
          ]
        },
        Context.user("Again")
      ]

      assert Enum.at(body(messages)["input"], 1) == %{
               "type" => "model_output",
               "content" => [%{"type" => "text", "text" => ""}]
             }
    end

    test "annotated empty text is kept so citations survive the round trip" do
      annotations = [%{type: "url_citation", url: "https://src.test"}]

      messages = [
        Context.user("Hi"),
        %Message{
          role: :assistant,
          content: [%ContentPart{type: :text, text: "", metadata: %{annotations: annotations}}]
        },
        Context.user("Again")
      ]

      assert Enum.at(body(messages)["input"], 1) == %{
               "type" => "model_output",
               "content" => [
                 %{
                   "type" => "text",
                   "text" => "",
                   "annotations" => [%{"type" => "url_citation", "url" => "https://src.test"}]
                 }
               ]
             }
    end

    test "rejects messages with roles the Interactions API cannot express" do
      assert_raise Parameter, ~r/Unsupported message role for Interactions API: :critic/, fn ->
        body([Context.user("Hi"), %Message{role: :critic, content: [ContentPart.text("No")]}])
      end
    end
  end

  describe "function results" do
    setup do
      calls = [
        ToolCall.new("call_other", "other_tool", "{}"),
        ToolCall.new("call_1", "lookup", ~s({"q":"x"}))
      ]

      %{history: [Context.user("Look it up"), Context.assistant("", tool_calls: calls)]}
    end

    test "resolves the function name from the matching assistant tool call", %{history: history} do
      result =
        function_result(history, %Message{
          role: :tool,
          tool_call_id: "call_1",
          content: [ContentPart.text("done")]
        })

      assert result == %{
               "type" => "function_result",
               "call_id" => "call_1",
               "name" => "lookup",
               "result" => [%{"type" => "text", "text" => "done"}]
             }
    end

    test "encodes tool output metadata by type", %{history: history} do
      outputs = [
        {"plain text", "plain text"},
        {[1, %{a: 2}], ~s([1,{"a":2}])},
        {42, "42"},
        {{:ok, 1}, "{:ok, 1}"}
      ]

      for {output, expected} <- outputs do
        message = %Message{
          role: :tool,
          tool_call_id: "call_1",
          content: [ContentPart.text("ignored")],
          metadata: %{tool_output: output}
        }

        assert function_result(history, message)["result"] == expected
      end
    end

    test "explicit multimodal content is sent as content blocks", %{history: history} do
      message = %Message{
        role: :tool,
        tool_call_id: "call_1",
        content: [ContentPart.text("chart:"), ContentPart.image(<<7>>, "image/png")],
        metadata: %{
          tool_output: %{"ignored" => true},
          req_llm_tool_result_content_source: :explicit
        }
      }

      assert function_result(history, message)["result"] == [
               %{"type" => "text", "text" => "chart:"},
               %{"type" => "image", "data" => Base.encode64(<<7>>), "mime_type" => "image/png"}
             ]
    end

    test "requires a non-empty tool_call_id", %{history: history} do
      assert_raise Parameter, ~r/requires :tool_call_id/, fn ->
        body(
          history ++ [%Message{role: :tool, tool_call_id: "", content: [ContentPart.text("x")]}]
        )
      end
    end
  end

  defp function_result(history, message) do
    body(history ++ [message])["input"] |> List.last()
  end

  defp body(messages, opts \\ []) do
    {:ok, request} =
      Google.prepare_request(
        :chat,
        @model_id,
        %Context{messages: messages},
        [api_key: @api_key, google_api: :interactions] ++ opts
      )

    Google.encode_body(request).options[:json]
  end
end

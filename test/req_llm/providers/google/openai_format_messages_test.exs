defmodule ReqLLM.Providers.Google.OpenAIFormatMessagesTest do
  @moduledoc """
  Gemini encoding of OpenAI-format message maps passed as the `:messages` request option.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google

  describe "system instructions" do
    test "joins string-keyed and atom-keyed system messages from text parts" do
      body =
        encode([
          %{"role" => "system", "content" => [%{"type" => "text", "text" => "Be terse."}]},
          %{role: :system, content: [%{type: :text, content: "Cite sources."}, "!"]},
          %{"role" => :system, "content" => "Use metric units."},
          %{role: :system, content: [%{text: "Plain map. "}, %{"text" => "String map."}]},
          %{"role" => "user", "content" => "Hi"}
        ])

      assert body["systemInstruction"] == %{
               "parts" => [
                 %{
                   "text" =>
                     "Be terse.\n\nCite sources.!\n\nUse metric units.\n\nPlain map. String map."
                 }
               ]
             }

      assert body["contents"] == [%{"role" => "user", "parts" => [%{"text" => "Hi"}]}]
    end

    test "system messages without usable content contribute an empty instruction" do
      body = encode([%{role: :system}, %{"role" => "user", "content" => "Hi"}])

      assert body["systemInstruction"] == %{"parts" => [%{"text" => ""}]}
    end
  end

  describe "roles" do
    test "maps atom and string roles to Gemini roles and keeps unknown roles verbatim" do
      body =
        encode([
          %{role: :user, content: "u1"},
          %{role: :assistant, content: "a1"},
          %{"role" => "critic", "content" => "c1"},
          %{role: :narrator, content: "n1"},
          %{"content" => "no role"}
        ])

      assert Enum.map(body["contents"], & &1["role"]) == [
               "user",
               "model",
               "critic",
               "narrator",
               "user"
             ]

      assert List.last(body["contents"])["parts"] == [%{"text" => "no role"}]
    end

    test "a message with nil content and no tool calls is left out" do
      body = encode([%{role: :user, content: "Hi"}, %{role: :assistant, content: nil}])

      assert body["contents"] == [%{"role" => "user", "parts" => [%{"text" => "Hi"}]}]
    end

    test "messages without parts are left out before same-role messages merge" do
      body =
        encode([
          %{role: :user, content: nil},
          %{role: :assistant, content: "x"},
          %{role: :user, content: "a"},
          %{role: :assistant, content: nil},
          %{role: :user, content: "b"}
        ])

      assert body["contents"] == [
               %{"role" => "model", "parts" => [%{"text" => "x"}]},
               %{"role" => "user", "parts" => [%{"text" => "a"}, %{"text" => "b"}]}
             ]
    end

    test "a request with only system messages sends no contents and does not raise" do
      body = encode([%{role: :system, content: "sys"}])

      assert body["systemInstruction"] == %{"parts" => [%{"text" => "sys"}]}
      assert body["contents"] == []
    end

    test "raises when no message has any parts" do
      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/at least one message/, fn ->
        encode([%{role: :system, content: "sys"}, %{role: :assistant, content: nil}])
      end
    end
  end

  describe "tool calls and results" do
    test "string-keyed tool calls become functionCall parts with decoded arguments" do
      body =
        encode([
          %{"role" => "user", "content" => "Weather?"},
          %{
            "role" => "assistant",
            "content" => "",
            "tool_calls" => [
              %{
                "id" => "call_b",
                "type" => "function",
                "function" => %{"name" => "get_time", "arguments" => ~s({"tz":"UTC"})}
              },
              %{
                "id" => "call_a",
                "type" => "function",
                "function" => %{"name" => "get_weather", "arguments" => ~s({"city":"Oslo"})}
              }
            ]
          },
          %{role: :tool, tool_call_id: "call_a", name: "get_weather", content: "rainy"},
          %{
            "role" => "tool",
            "tool_call_id" => "call_b",
            "name" => "get_time",
            "content" => "noon"
          }
        ])

      [_user, model_entry, tool_entry] = body["contents"]

      assert model_entry["role"] == "model"

      assert model_entry["parts"] |> Enum.map(& &1["functionCall"]) ==
               [
                 %{"name" => "get_time", "args" => %{"tz" => "UTC"}},
                 %{"name" => "get_weather", "args" => %{"city" => "Oslo"}}
               ]

      assert tool_entry["role"] == "user"

      assert Enum.map(tool_entry["parts"], & &1["functionResponse"]["name"]) == [
               "get_time",
               "get_weather"
             ]
    end

    test "function calls with an atom type, no type or mixed keys become functionCall parts" do
      calls = [
        %{id: "c1", type: :function, function: %{name: "f", arguments: ~s({"a":1})}},
        %{"id" => "c1", "function" => %{"name" => "f", "arguments" => ~s({"a":1})}},
        %{"id" => "c1", "type" => "function", "function" => %{name: "f", arguments: ~s({"a":1})}},
        %{id: "c1", type: "function", function: %{"name" => "f", "arguments" => ~s({"a":1})}},
        %{id: "c1", type: "function", function: %{name: :f, arguments: ~s({"a":1})}},
        %ReqLLM.ToolCall{
          id: "c1",
          type: "function",
          function: %{name: :f, arguments: ~s({"a":1})}
        }
      ]

      for call <- calls do
        body =
          encode([
            %{role: :user, content: "q"},
            %{role: :assistant, content: "", tool_calls: [call]},
            %{role: :tool, tool_call_id: "c1", name: "f", content: "r"}
          ])

        assert Enum.map(
                 body["contents"],
                 &{&1["role"],
                  Enum.map(&1["parts"], fn part -> Map.delete(part, "thoughtSignature") end)}
               ) ==
                 [
                   {"user", [%{"text" => "q"}]},
                   {"model", [%{"functionCall" => %{"name" => "f", "args" => %{"a" => 1}}}]},
                   {"user",
                    [%{"functionResponse" => %{"name" => "f", "response" => %{"content" => "r"}}}]}
                 ],
               "call: #{inspect(call)}"
      end
    end

    test "tool calls Gemini cannot represent raise instead of being dropped" do
      custom = %{
        "id" => "c9",
        "type" => "custom",
        "custom" => %{"name" => "apply_patch", "input" => "*** Begin Patch"}
      }

      messages = [
        %{"role" => "user", "content" => "Patch the file"},
        %{"role" => "assistant", "content" => "", "tool_calls" => [custom]},
        %{"role" => "tool", "tool_call_id" => "c9", "name" => "apply_patch", "content" => "ok"},
        %{"role" => "user", "content" => "Thanks, next?"}
      ]

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/"c9".*"custom"/, fn -> encode(messages) end

      retrieval = [
        %{role: :user, content: "q"},
        %{
          role: :assistant,
          content: "",
          tool_calls: [
            %{id: "c1", type: "function", function: %{name: "f", arguments: "{}"}},
            %{id: "r1", type: "retrieval"}
          ]
        }
      ]

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/"r1".*"retrieval"/, fn ->
        encode(retrieval)
      end

      for {id, function} <- [
            {"no_name", %{arguments: "{}"}},
            {"nil_name", %{name: nil, arguments: "{}"}},
            {"no_args", %{name: "f"}},
            {"map_args", %{name: "f", arguments: %{"a" => 1}}}
          ] do
        assert_raise ReqLLM.Error.Invalid.Parameter, ~r/"#{id}"/, fn ->
          encode([
            %{role: :user, content: "q"},
            %{
              role: :assistant,
              content: "",
              tool_calls: [%{id: id, type: "function", function: function}]
            }
          ])
        end
      end

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user("Patch it"),
          ReqLLM.Context.assistant("",
            tool_calls: [%{ReqLLM.ToolCall.new("c9", "apply_patch", "{}") | type: "custom"}]
          ),
          ReqLLM.Context.tool_result("c9", "apply_patch", "ok"),
          ReqLLM.Context.user("next?")
        ])

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/"c9".*"custom"/, fn ->
        Google.encode_body(%Req.Request{
          options: [model: "gemini-2.5-flash", operation: :chat, stream: false, context: context]
        })
      end
    end

    test "tool results without a name are attributed to an unknown function" do
      body =
        encode([
          %{role: :tool, tool_call_id: "call_1", content: [%{type: :text, text: "42"}]}
        ])

      assert [%{"role" => "user", "parts" => [%{"functionResponse" => response}]}] =
               body["contents"]

      assert response == %{"name" => "unknown", "response" => %{"content" => "42"}}
    end

    test "tool result output metadata is sent as the function response" do
      body =
        encode([
          %{
            role: :tool,
            tool_call_id: "call_1",
            name: "lookup",
            content: "ignored",
            metadata: %{tool_output: "from metadata"}
          },
          %{
            role: :tool,
            tool_call_id: "call_2",
            name: "count",
            content: "ignored",
            metadata: %{tool_output: 7}
          }
        ])

      [%{"parts" => [first, second]}] = body["contents"]
      assert first["functionResponse"]["response"] == %{"content" => "from metadata"}
      assert second["functionResponse"]["response"] == %{"content" => "7"}
    end

    test "explicit tool result content joins its text parts" do
      body =
        encode([
          %{
            role: :tool,
            tool_call_id: "call_1",
            name: "lookup",
            content: [%{type: :text, text: "a"}, "b", %{"type" => "text", "text" => "c"}, 1],
            metadata: %{
              tool_output: %{"ignored" => true},
              req_llm_tool_result_content_source: :explicit
            }
          }
        ])

      [%{"parts" => [%{"functionResponse" => %{"response" => response}}]}] = body["contents"]
      assert response == %{"content" => "abc"}
    end

    test "non-list explicit tool result content encodes as empty text" do
      body =
        encode([
          %{
            role: :tool,
            tool_call_id: "call_1",
            name: "lookup",
            content: %{"unexpected" => "shape"},
            metadata: %{"req_llm_tool_result_content_source" => "explicit"}
          }
        ])

      [%{"parts" => [%{"functionResponse" => %{"response" => response}}]}] = body["contents"]
      assert response == %{"content" => ""}
    end
  end

  describe "content parts" do
    test "encodes text part variants as Gemini text parts" do
      body =
        encode([
          %{
            role: :user,
            content: [
              %{type: :text, content: "a"},
              %{"type" => "text", "text" => "b"},
              %{"text" => "c"},
              "d",
              42
            ]
          }
        ])

      assert [%{"parts" => parts}] = body["contents"]

      assert parts == [
               %{"text" => "a"},
               %{"text" => "b"},
               %{"text" => "c"},
               %{"text" => "d"},
               %{"text" => "42"}
             ]
    end

    test "legacy inline file data is base64 encoded with its media type" do
      body =
        encode([
          %{
            role: :user,
            content: [%{type: :file, data: <<1, 2, 3>>, media_type: "application/pdf"}]
          }
        ])

      assert [%{"parts" => [%{"inline_data" => inline}]}] = body["contents"]
      assert inline == %{"mime_type" => "application/pdf", "data" => Base.encode64(<<1, 2, 3>>)}
    end

    test "image and video URL parts take their mime type from the nested url map" do
      body =
        encode([
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "image_url",
                "image_url" => %{"url" => "https://x.test/a", "media_type" => "image/heic"}
              },
              %{
                type: "video_url",
                video_url: %{url: "gs://bucket/clip", media_type: "video/webm"}
              },
              %{
                "type" => "video_url",
                "video_url" => %{"url" => "https://x.test/v", "media_type" => "video/quicktime"}
              },
              %{
                type: :image_url,
                image_url: %{url: "https://x.test/i", media_type: "image/avif"}
              },
              %{"type" => "image_url", "url" => "https://x.test/p", "media_type" => "image/bmp"}
            ]
          }
        ])

      assert [%{"parts" => parts}] = body["contents"]

      assert Enum.map(parts, & &1["fileData"]) == [
               %{"fileUri" => "https://x.test/a", "mimeType" => "image/heic"},
               %{"fileUri" => "gs://bucket/clip", "mimeType" => "video/webm"},
               %{"fileUri" => "https://x.test/v", "mimeType" => "video/quicktime"},
               %{"fileUri" => "https://x.test/i", "mimeType" => "image/avif"},
               %{"fileUri" => "https://x.test/p", "mimeType" => "image/bmp"}
             ]
    end

    test "octet-stream and data URIs without a media type are handled conservatively" do
      body =
        encode([
          %{
            role: :user,
            content: [
              %{
                type: :image_url,
                url: "https://x.test/blob",
                media_type: "application/octet-stream"
              },
              %{type: :image_url, url: "data:;base64,AAAA"},
              %{type: :image_url},
              %{"type" => "video_url"}
            ]
          }
        ])

      assert [%{"parts" => [octet, data_uri, missing_atom, missing_string]}] = body["contents"]
      assert octet == %{"fileData" => %{"fileUri" => "https://x.test/blob"}}
      assert data_uri == %{"inline_data" => %{"mime_type" => "image/jpeg", "data" => "AAAA"}}
      assert missing_atom["text"] =~ "image_url"
      assert missing_string["text"] =~ "video_url"
    end
  end

  describe "context video URLs" do
    test "video_url content parts are sent as fileData with their media type" do
      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user([
            %ContentPart{type: :video_url, url: "https://youtu.be/abc", media_type: "video/mp4"},
            %ContentPart{type: :video_url, url: "https://youtu.be/xyz", media_type: ""}
          ])
        ])

      body =
        %Req.Request{options: [model: "gemini-2.5-flash", context: context, stream: false]}
        |> Google.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert [%{"parts" => [first, second]}] = body["contents"]

      assert first == %{
               "fileData" => %{"fileUri" => "https://youtu.be/abc", "mimeType" => "video/mp4"}
             }

      assert second == %{"fileData" => %{"fileUri" => "https://youtu.be/xyz"}}
    end
  end

  describe "non-streaming calls" do
    @no_request [plug: &__MODULE__.no_request/1, retry: false]
    @vertex [access_token: "t", project_id: "p", region: "us-central1"]

    test "return encoding errors as Invalid.Parameter tuples on Google and Vertex" do
      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user("Patch it"),
          ReqLLM.Context.assistant("",
            tool_calls: [%{ReqLLM.ToolCall.new("c9", "apply_patch", "{}") | type: "custom"}]
          ),
          ReqLLM.Context.tool_result("c9", "apply_patch", "ok")
        ])

      tuple_schema = %{
        "type" => "object",
        "properties" => %{
          "pair" => %{"type" => "array", "items" => [%{"type" => "string"}]}
        }
      }

      calls = [
        {~r/"c9".*"custom"/,
         fn -> ReqLLM.generate_text("google:gemini-2.5-flash", context, google_opts()) end},
        {~r/"c9".*"custom"/,
         fn ->
           ReqLLM.generate_object(
             "google:gemini-2.5-flash",
             context,
             [name: [type: :string]],
             google_opts()
           )
         end},
        {~r/tuple arrays not supported/,
         fn ->
           ReqLLM.generate_object("google:gemini-2.0-flash", "Hi", tuple_schema, google_opts())
         end},
        {~r/"c9".*"custom"/,
         fn -> ReqLLM.generate_text("google_vertex:gemini-2.5-flash", context, vertex_opts()) end},
        {~r/"c9".*"custom"/,
         fn ->
           ReqLLM.generate_object(
             "google_vertex:gemini-2.5-flash",
             context,
             [name: [type: :string]],
             vertex_opts()
           )
         end}
      ]

      for {message, call} <- calls do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} = call.()
        assert Exception.message(error) =~ message
      end
    end

    defp google_opts, do: [api_key: "test-key", req_http_options: @no_request]
    defp vertex_opts, do: @vertex ++ [req_http_options: @no_request]
  end

  def no_request(_conn), do: flunk("the request should not be sent")

  defp encode(messages) do
    %Req.Request{
      options: [model: "gemini-2.5-flash", operation: :chat, stream: false, messages: messages]
    }
    |> Google.encode_body()
    |> ReqLLM.Test.Helpers.json_body()
  end
end

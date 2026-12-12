defmodule ReqLLM.Providers.Google.HistoryCompatibilityTest do
  @moduledoc """
  Google context compatibility for role merging and assistant tool history.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Google, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.Google

  describe "Gemini message conversion" do
    alias ReqLLM.Message.ContentPart
    alias ReqLLM.Providers.Google.MessageEncoder

    test "raw messages retain signed calls, skip blank call text and tolerate missing content" do
      call = %{
        "type" => "function",
        "function" => %{
          "name" => "lookup",
          "arguments" => "{}",
          "metadata" => %{"thought_signature" => "real"}
        }
      }

      messages = [
        %{"role" => "assistant", "content" => "", "tool_calls" => [call]},
        %{"role" => "user", "content" => nil}
      ]

      assert {nil,
              [
                %{
                  role: "model",
                  parts: [
                    %{functionCall: %{name: "lookup", args: args}, thoughtSignature: "real"}
                  ]
                },
                %{role: "user", parts: []}
              ]} =
               MessageEncoder.split_messages_for_gemini(messages, "gemini-3-pro")

      assert args == %{}
    end

    test "media before signed text does not take its signature" do
      parts = [
        ContentPart.image_url("gs://bucket/image.png"),
        ContentPart.text("Next", %{thought_signature: "signed"})
      ]

      ctx = Context.new([%ReqLLM.Message{role: :assistant, content: parts}])

      assert [%{content: [image, %{text: "Next", thought_signature: "signed"}]}] =
               MessageEncoder.encode_context_messages_for_gemini(ctx, "gemini-3-pro")

      assert image.type == "image_url"
      refute Map.has_key?(image, :thought_signature)
    end
  end

  describe "consecutive role merging for parallel tool results" do
    test "build_body merges multiple tool results into a single user entry" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      context =
        Context.new([
          Context.user("What's the weather in SF and NYC?"),
          Context.assistant("",
            tool_calls: [
              %ReqLLM.ToolCall{
                id: "call_1",
                type: "function",
                function: %{name: "get_weather", arguments: ~s({"location":"SF"})}
              },
              %ReqLLM.ToolCall{
                id: "call_2",
                type: "function",
                function: %{name: "get_weather", arguments: ~s({"location":"NYC"})}
              }
            ]
          ),
          Context.tool_result("call_1", "get_weather", "72F sunny"),
          Context.tool_result("call_2", "get_weather", "58F cloudy")
        ])

      body = Google.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)
      contents = decoded["contents"]

      tool_result_entries =
        Enum.filter(contents, fn entry ->
          Enum.any?(entry["parts"], &Map.has_key?(&1, "functionResponse"))
        end)

      assert length(tool_result_entries) == 1,
             "Expected tool results merged into 1 entry, got #{length(tool_result_entries)}"

      [merged] = tool_result_entries
      fn_parts = Enum.filter(merged["parts"], &Map.has_key?(&1, "functionResponse"))
      assert length(fn_parts) == 2

      names = Enum.map(fn_parts, & &1["functionResponse"]["name"])
      assert "get_weather" in names
    end

    test "build_body preserves non-consecutive same-role entries separately" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      context =
        Context.new([
          Context.user("Hello"),
          Context.assistant("Hi there!"),
          Context.user("How are you?")
        ])

      body = Google.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)
      contents = decoded["contents"]

      user_entries = Enum.filter(contents, &(&1["role"] == "user"))
      assert length(user_entries) == 2
    end

    test "build_body merges multiple tool results and follow-up user messages separately" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      context =
        Context.new([
          Context.user("What's the weather in SF and NYC?"),
          Context.assistant("",
            tool_calls: [
              %ReqLLM.ToolCall{
                id: "call_1",
                type: "function",
                function: %{name: "get_weather", arguments: ~s({"location":"SF"})}
              },
              %ReqLLM.ToolCall{
                id: "call_2",
                type: "function",
                function: %{name: "get_weather", arguments: ~s({"location":"NYC"})}
              }
            ]
          ),
          Context.tool_result("call_1", "get_weather", "72F sunny"),
          Context.tool_result("call_2", "get_weather", "58F cloudy"),
          Context.user("What happened?"),
          Context.user("Did the tool calls succeed?")
        ])

      body = Google.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)
      contents = decoded["contents"]

      tool_result_entries =
        Enum.filter(contents, fn entry ->
          Enum.any?(entry["parts"], &Map.has_key?(&1, "functionResponse"))
        end)

      assert length(tool_result_entries) == 1,
             "Expected tool results merged into 1 entry, got #{length(tool_result_entries)}"

      [merged_tool_results] = tool_result_entries
      fn_parts = Enum.filter(merged_tool_results["parts"], &Map.has_key?(&1, "functionResponse"))
      assert length(fn_parts) == 2

      names = Enum.map(fn_parts, & &1["functionResponse"]["name"])
      assert "get_weather" in names

      non_tool_result_user_entries =
        Enum.filter(contents, fn entry ->
          entry["role"] == "user" and
            not Enum.any?(entry["parts"], &Map.has_key?(&1, "functionResponse"))
        end)

      assert length(non_tool_result_user_entries) == 2,
             "Expected 2 non-tool user messages, got #{length(non_tool_result_user_entries)}"

      [initial_user, merged_follow_up_user] = non_tool_result_user_entries

      ["What's the weather in SF and NYC?"] = Enum.map(initial_user["parts"], & &1["text"])

      ["What happened?", "Did the tool calls succeed?"] =
        Enum.map(merged_follow_up_user["parts"], & &1["text"])
    end
  end

  describe "tool-only assistant history" do
    test "omits synthetic empty text while preserving signed calls, reasoning and results" do
      weather_call =
        "call_weather"
        |> ReqLLM.ToolCall.new("get_weather", ~s({"location":"SF"}))
        |> ReqLLM.ToolCall.put_metadata(%{thought_signature: "weather_signature"})

      time_call =
        "call_time"
        |> ReqLLM.ToolCall.new("get_time", ~s({"location":"NYC"}))
        |> ReqLLM.ToolCall.put_metadata(%{thought_signature: "time_signature"})

      call_parts = [
        %{
          "functionCall" => %{"name" => "get_weather", "args" => %{"location" => "SF"}},
          "thoughtSignature" => "weather_signature"
        },
        %{
          "functionCall" => %{"name" => "get_time", "args" => %{"location" => "NYC"}},
          "thoughtSignature" => "time_signature"
        }
      ]

      reasoning = %ReqLLM.Message.ReasoningDetails{
        text: "Check both cities.",
        signature: "reasoning_signature",
        encrypted?: true,
        provider: :google,
        format: "google-gemini-v1",
        index: 0,
        provider_data: %{"thought" => true}
      }

      for reasoning_details <- [nil, [reasoning]] do
        assistant = %ReqLLM.Message{
          role: :assistant,
          content: [],
          tool_calls: [weather_call, time_call],
          reasoning_details: reasoning_details
        }

        context =
          Context.new([
            Context.user("Check SF weather and NYC time."),
            assistant,
            Context.tool_result("call_weather", "get_weather", "sunny"),
            Context.tool_result("call_time", "get_time", "noon")
          ])

        thought_parts =
          if reasoning_details do
            [
              %{
                "text" => "Check both cities.",
                "thought" => true,
                "thoughtSignature" => "reasoning_signature"
              }
            ]
          else
            []
          end

        for body <- google_chat_bodies(context) do
          assert body["contents"] == [
                   %{
                     "role" => "user",
                     "parts" => [%{"text" => "Check SF weather and NYC time."}]
                   },
                   %{"role" => "model", "parts" => thought_parts ++ call_parts},
                   %{
                     "role" => "user",
                     "parts" => [
                       %{
                         "functionResponse" => %{
                           "name" => "get_weather",
                           "response" => %{"content" => "sunny"}
                         }
                       },
                       %{
                         "functionResponse" => %{
                           "name" => "get_time",
                           "response" => %{"content" => "noon"}
                         }
                       }
                     ]
                   }
                 ]
        end
      end
    end

    test "preserves visible text and real empty text parts alongside tool calls" do
      call =
        "call_1"
        |> ReqLLM.ToolCall.new("get_weather", ~s({"location":"SF"}))
        |> ReqLLM.ToolCall.put_metadata(%{thought_signature: "call_signature"})

      visible = ReqLLM.Message.ContentPart.text("Checking.")
      empty = ReqLLM.Message.ContentPart.text("")

      for {content, text_parts} <- [
            {"Checking.", [%{"text" => "Checking."}]},
            {[empty, visible], [%{"text" => ""}, %{"text" => "Checking."}]}
          ] do
        context = Context.new([Context.assistant(content, tool_calls: [call])])

        for body <- google_chat_bodies(context) do
          assert body["contents"] == [
                   %{
                     "role" => "model",
                     "parts" =>
                       text_parts ++
                         [
                           %{
                             "functionCall" => %{
                               "name" => "get_weather",
                               "args" => %{"location" => "SF"}
                             },
                             "thoughtSignature" => "call_signature"
                           }
                         ]
                   }
                 ]
        end
      end
    end

    test "preserves empty text for ordinary user and non-tool assistant messages" do
      context = Context.new([Context.user(""), Context.assistant([])])

      for body <- google_chat_bodies(context) do
        assert body["contents"] == [
                 %{"role" => "user", "parts" => [%{"text" => ""}]},
                 %{"role" => "model", "parts" => [%{"text" => ""}]}
               ]
      end
    end
  end

  defp google_chat_bodies(context) do
    model = ReqLLM.model!("google:gemini-2.5-flash")
    opts = [api_key: "test"]

    {:ok, request} = Google.prepare_request(:chat, model, context, opts)

    {:ok, stream_request} =
      Google.prepare_request(:chat, model, context, Keyword.put(opts, :stream, true))

    [decoded_request_body(request), decoded_request_body(stream_request)]
  end
end

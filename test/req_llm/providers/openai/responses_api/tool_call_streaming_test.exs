defmodule Provider.OpenAI.ResponsesAPI.ToolCallStreamingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAI.ResponsesAPI
  alias ReqLLM.StreamChunk

  setup do
    {:ok, model} = ReqLLM.model("openai:gpt-5")
    {:ok, model: model}
  end

  describe "legacy function call events" do
    test "a function_call delta emits the tool call and its argument fragment", %{model: model} do
      event = %{
        "type" => "response.function_call.delta",
        "output_index" => 2,
        "call_id" => "call_9",
        "delta" => %{"name" => "add", "arguments" => ~s({"a":1})}
      }

      assert [
               %StreamChunk{type: :tool_call, name: "add", metadata: call_meta},
               %StreamChunk{type: :meta, metadata: %{tool_call_args: args}}
             ] = decode([event], model)

      assert call_meta.id == "call_9"
      assert call_meta.index == 2
      assert args == %{index: 2, fragment: ~s({"a":1})}
    end

    test "a function_call delta with only arguments emits just the fragment", %{model: model} do
      event = %{
        "type" => "response.function_call.delta",
        "index" => 1,
        "delta" => %{"name" => "", "arguments" => "{}"}
      }

      assert [%StreamChunk{type: :meta, metadata: %{tool_call_args: %{index: 1, fragment: "{}"}}}] =
               decode([event], model)
    end

    test "function_call deltas without usable content emit nothing", %{model: model} do
      for delta <- [%{}, %{"name" => nil, "arguments" => ""}, "text"] do
        assert decode([%{"type" => "response.function_call.delta", "delta" => delta}], model) ==
                 []
      end
    end

    test "a name delta starts a tool call that expects argument fragments", %{model: model} do
      event = %{
        "type" => "response.function_call.name.delta",
        "output_index" => 1,
        "id" => "call_8",
        "delta" => "mul"
      }

      assert [%StreamChunk{type: :tool_call, name: "mul", metadata: metadata}] =
               decode([event], model)

      assert metadata == %{id: "call_8", index: 1, expects_arg_fragments: true}

      assert decode([%{"type" => "response.function_call.name.delta", "delta" => ""}], model) ==
               []
    end
  end

  describe "function call arguments" do
    test "empty argument deltas emit nothing", %{model: model} do
      assert decode(
               [%{"type" => "response.function_call_arguments.delta", "delta" => ""}],
               model
             ) == []
    end

    test "arguments.done carries the full arguments when no fragment was streamed", %{
      model: model
    } do
      event = %{
        "type" => "response.function_call_arguments.done",
        "output_index" => 1,
        "arguments" => ~s({"x":2})
      }

      assert [%StreamChunk{metadata: %{tool_call_args: %{index: 1, fragment: ~s({"x":2})}}}] =
               decode([event], model)
    end

    test "arguments.done adds nothing after fragments were streamed", %{model: model} do
      events = [
        %{
          "type" => "response.function_call_arguments.delta",
          "output_index" => 1,
          "delta" => "{}"
        },
        %{
          "type" => "response.function_call_arguments.done",
          "output_index" => 1,
          "arguments" => "{}"
        }
      ]

      assert [%StreamChunk{metadata: %{tool_call_args: %{fragment: "{}"}}}] =
               decode(events, model)
    end
  end

  describe "output items" do
    test "output item events without an item emit nothing", %{model: model} do
      for type <- ["response.output_item.added", "response.output_item.done"] do
        assert decode([%{"type" => type, "output_index" => 0}], model) == []
      end

      assert decode([%{"type" => "response.output_item.added", "item" => %{"id" => "x"}}], model) ==
               []
    end

    test "a repeated builtin completion streams its arguments and latest status", %{
      model: model
    } do
      item = %{
        "type" => "web_search_call",
        "id" => "ws_1",
        "status" => "completed",
        "action" => %{"query" => "weather"}
      }

      events = [
        %{"type" => "response.output_item.done", "output_index" => 0, "item" => item},
        %{
          "type" => "response.output_item.done",
          "output_index" => 0,
          "item" => %{item | "status" => "failed"}
        }
      ]

      assert [
               %StreamChunk{type: :tool_call, name: "web_search_call"},
               %StreamChunk{metadata: %{tool_call_args: args}},
               %StreamChunk{metadata: %{tool_call_metadata: status}}
             ] = decode(events, model)

      assert args.index == 0
      assert args.builtin? == true
      assert Jason.decode!(args.fragment) == %{"action" => %{"query" => "weather"}}
      assert status == %{index: 0, metadata: %{status: "failed"}}
    end

    test "an annotation event without an annotation emits nothing", %{model: model} do
      assert decode([%{"type" => "response.output_text.annotation.added"}], model) == []
    end
  end

  describe "hosted tool usage" do
    test "counts distinct hosted tool calls seen across event shapes", %{model: model} do
      events = [
        %{"type" => "response.web_search_call.in_progress", "item_id" => "ws_1"},
        %{"type" => "response.web_search_call.completed", "item_id" => "ws_1"},
        %{
          "type" => "response.file_search_call.searching",
          "file_search_call" => %{"id" => "fs_1"}
        },
        %{
          "type" => "response.output_item.added",
          "output_index" => 3,
          "item" => %{"type" => "mcp_call", "id" => "mcp_1"}
        },
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_1",
            "status" => "completed",
            "service_tier" => "default",
            "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
          }
        }
      ]

      terminal = events |> decode(model) |> List.last()

      assert terminal.metadata.terminal? == true
      assert terminal.metadata.provider_meta["service_tier"] == "default"

      assert terminal.metadata.usage.tool_usage == %{
               web_search: %{count: 1, unit: :call},
               file_search: %{count: 1, unit: :call},
               mcp: %{count: 1, unit: :call}
             }
    end

    test "reports hosted tool usage on [DONE] when no usage event arrived", %{model: model} do
      events = [
        %{"type" => "response.web_search_call.in_progress", "item_id" => "ws_1"},
        "[DONE]"
      ]

      assert [%StreamChunk{type: :meta, metadata: metadata}] = decode(events, model)
      assert metadata.terminal? == true
      assert metadata.usage == %{tool_usage: %{web_search: %{count: 1, unit: :call}}}
    end

    test "keeps the larger of the reported and observed tool call counts", %{model: model} do
      events = [
        %{"type" => "response.web_search_call.in_progress", "item_id" => "ws_1"},
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_2",
            "status" => "completed",
            "output" => [
              %{"type" => "web_search_call", "id" => "ws_1"},
              %{"type" => "web_search_call", "id" => "ws_2"}
            ],
            "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
          }
        }
      ]

      terminal = events |> decode(model) |> List.last()
      assert terminal.metadata.usage.tool_usage.web_search == %{count: 2, unit: :call}
    end
  end

  defp decode(events, model) do
    {chunks, _state} =
      Enum.flat_map_reduce(events, ResponsesAPI.init_stream_state(), fn data, state ->
        ResponsesAPI.decode_stream_event(%{data: data}, model, state)
      end)

    chunks
  end
end

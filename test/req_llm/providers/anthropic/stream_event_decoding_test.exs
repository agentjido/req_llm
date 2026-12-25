defmodule ReqLLM.Providers.Anthropic.StreamEventDecodingTest do
  @moduledoc """
  Tests Anthropic SSE event decoding edge cases: legacy thinking keys, server
  tool blocks, partial content block sequences and terminal events.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.StreamChunk

  setup do
    %{model: ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")}
  end

  describe "decode_stream_event/2" do
    test "ignores events without a data map", %{model: model} do
      assert Anthropic.decode_stream_event(%{event: "ping"}, model) == []
      assert Anthropic.decode_stream_event(%{data: "[DONE]"}, model) == []
    end

    test "emits thinking from either thinking or text keys", %{model: model} do
      events = [
        start(0, %{"type" => "thinking", "thinking" => "Plan A"}),
        start(1, %{"type" => "thinking", "text" => "Plan B"}),
        delta(1, %{"type" => "thinking_delta", "text" => " continued"})
      ]

      chunks = Enum.flat_map(events, &Anthropic.decode_stream_event(event(&1), model))

      assert Enum.map(chunks, &{&1.type, &1.text}) == [
               {:thinking, "Plan A"},
               {:thinking, "Plan B"},
               {:thinking, " continued"}
             ]
    end

    test "emits server tool results as provider blocks and skips unknown blocks", %{model: model} do
      result = %{
        "type" => "web_search_tool_result",
        "tool_use_id" => "srvtoolu_1",
        "content" => []
      }

      assert [%StreamChunk{type: :content_part, content_part: part}] =
               Anthropic.decode_stream_event(event(start(0, result)), model)

      assert part == ContentPart.provider_block(:anthropic, result)
      assert Anthropic.decode_stream_event(event(start(1, %{"type" => "image"})), model) == []
      assert Anthropic.decode_stream_event(event(start(2, %{"text" => "untyped"})), model) == []
    end
  end

  describe "decode_stream_event/3 terminal events" do
    test "a message_start without id, model or usage emits nothing", %{model: model} do
      assert {[], _state} = decode(model, [%{"type" => "message_start", "message" => %{}}])
    end

    test "message_start ignores a non-string id", %{model: model} do
      event = %{"type" => "message_start", "message" => %{"id" => 7, "model" => "claude-x"}}

      assert {[%StreamChunk{type: :meta, metadata: meta}], _state} = decode(model, [event])
      assert meta == %{response_model: "claude-x"}
    end

    test "a message_delta without stop_reason reports usage and an unknown finish", %{
      model: model
    } do
      event = %{
        "type" => "message_delta",
        "delta" => %{},
        "usage" => %{"output_tokens" => 9}
      }

      assert {[usage_chunk, finish_chunk], _state} = decode(model, [event])
      assert usage_chunk.metadata.usage.output_tokens == 9
      assert finish_chunk.metadata == %{finish_reason: :unknown, terminal?: true}
    end

    test "an error event without a message gets a default reason", %{model: model} do
      event = %{"type" => "error", "error" => %{"type" => "overloaded_error"}}

      assert {[%StreamChunk{metadata: meta}], _state} = decode(model, [event])
      assert meta.finish_reason == :error
      assert meta.terminal? == true
      assert meta.error.reason == "Anthropic stream error"
      assert meta.error.provider_code == "overloaded_error"
    end
  end

  describe "decode_stream_event/3 thinking blocks" do
    test "reads thinking text from a text key or defaults to empty", %{model: model} do
      events = [
        start(0, %{"type" => "thinking", "text" => "Via text"}),
        stop(0),
        start(1, %{"type" => "thinking"}),
        delta(1, %{"type" => "signature_delta", "signature" => "sig_1"}),
        stop(1)
      ]

      {chunks, _state} = decode(model, events)

      assert [
               %StreamChunk{type: :thinking, text: "Via text"},
               %StreamChunk{metadata: %{reasoning_details: [first]}},
               %StreamChunk{metadata: %{reasoning_details: [second]}}
             ] = chunks

      assert {first.text, first.index} == {"Via text", 0}
      assert {second.text, second.signature, second.index} == {"", "sig_1", 1}
    end

    test "flush returns unfinished thinking blocks in arrival order", %{model: model} do
      events = [
        start(3, %{"type" => "thinking", "thinking" => "first"}),
        start(1, %{"type" => "thinking", "thinking" => "second"})
      ]

      {_chunks, state} = decode(model, events)

      assert {[%StreamChunk{metadata: %{reasoning_details: details}}], _state} =
               Anthropic.flush_stream_state(model, state)

      assert Enum.map(details, &{&1.text, &1.index}) == [{"first", 0}, {"second", 1}]
    end
  end

  describe "decode_stream_event/3 empty thinking deltas" do
    test "answer a chunk that only says the model is still thinking", %{model: model} do
      {_chunks, state} =
        decode(model, [start(0, %{"type" => "thinking", "thinking" => ""})])

      for key <- ["thinking", "text"] do
        data = delta(0, %{"type" => "thinking_delta", key => ""})

        assert {[%StreamChunk{type: :meta, metadata: %{progress_only?: true}}], _state} =
                 Anthropic.decode_stream_event(event(data), model, state)
      end
    end

    test "answer the same after a server tool, where the block is kept raw", %{model: model} do
      result = %{
        "type" => "web_search_tool_result",
        "tool_use_id" => "srvtoolu_1",
        "content" => []
      }

      {_chunks, state} =
        decode(model, [start(0, result), start(1, %{"type" => "thinking", "thinking" => ""})])

      data = delta(1, %{"type" => "thinking_delta", "thinking" => ""})

      assert {[%StreamChunk{type: :meta, metadata: %{progress_only?: true}}], _state} =
               Anthropic.decode_stream_event(event(data), model, state)
    end
  end

  describe "decode_stream_event/3 content block replay" do
    test "blocks that do not start at index 0 are not replayed", %{model: model} do
      events = [
        start(1, %{"type" => "thinking", "thinking" => "x", "signature" => "s"}),
        stop(1),
        %{"type" => "message_stop"}
      ]

      {chunks, _state} = decode(model, events)

      refute Enum.any?(chunks, &Map.has_key?(&1.metadata, :anthropic_content_blocks))
    end

    test "a thinking delta without text stops the replay", %{model: model} do
      events = [
        start(0, %{"type" => "thinking", "thinking" => "x", "signature" => "s"}),
        delta(0, %{"type" => "thinking_delta"}),
        stop(0),
        %{"type" => "message_stop"}
      ]

      {chunks, _state} = decode(model, events)

      refute Enum.any?(chunks, &Map.has_key?(&1.metadata, :anthropic_content_blocks))
    end

    test "a tool block without input fragments keeps its start input", %{model: model} do
      tool = %{"type" => "tool_use", "id" => "toolu_1", "name" => "add", "input" => %{}}

      events = [
        start(0, %{"type" => "thinking", "thinking" => "x", "signature" => "s"}),
        stop(0),
        start(1, tool),
        stop(1),
        %{"type" => "message_delta", "delta" => %{"stop_reason" => "tool_use"}}
      ]

      {chunks, _state} = decode(model, events)

      assert %StreamChunk{metadata: %{anthropic_content_blocks: [_thinking, ^tool]}} =
               Enum.find(chunks, &Map.has_key?(&1.metadata, :anthropic_content_blocks))
    end
  end

  describe "decode_stream_event/3 server tool blocks" do
    test "a server tool use without fragments keeps its start input", %{model: model} do
      block = %{
        "type" => "server_tool_use",
        "id" => "srvtoolu_1",
        "name" => "web_search",
        "input" => %{}
      }

      {chunks, _state} = decode(model, [start(0, block), stop(0)])

      assert [%StreamChunk{type: :content_part, content_part: part}] = chunks
      assert part.data == block
    end

    test "undecodable input fragments keep the start input", %{model: model} do
      block = %{"type" => "server_tool_use", "id" => "srvtoolu_1", "name" => "web_search"}

      events = [
        start(0, block),
        delta(0, %{"type" => "input_json_delta", "partial_json" => ~s({"query": )}),
        stop(0)
      ]

      {[%StreamChunk{content_part: part}], _state} = decode(model, events)
      assert part.data == block
    end

    test "thinking after a server tool ignores unrelated deltas", %{model: model} do
      result = %{
        "type" => "web_search_tool_result",
        "tool_use_id" => "srvtoolu_1",
        "content" => []
      }

      thinking = %{"type" => "thinking", "thinking" => "Read it", "signature" => "sig"}

      events = [
        start(0, result),
        start(1, thinking),
        delta(1, %{"type" => "citations_delta", "citation" => %{}}),
        stop(1)
      ]

      {chunks, _state} = decode(model, events)

      assert [
               %StreamChunk{type: :content_part},
               %StreamChunk{type: :thinking, text: "Read it"},
               %StreamChunk{type: :content_part, content_part: part}
             ] = chunks

      assert part.data == thinking
    end
  end

  describe "decode_response/1 content shapes" do
    test "accepts string content and legacy thinking text", %{model: model} do
      assert {:ok, response} =
               Anthropic.Response.decode_response(
                 %{"id" => "msg_1", "content" => "Plain answer", "stop_reason" => "end_turn"},
                 model
               )

      assert ReqLLM.Response.text(response) == "Plain answer"

      assert {:ok, response} =
               Anthropic.Response.decode_response(
                 %{
                   "id" => "msg_2",
                   "content" => [
                     %{"type" => "thinking", "text" => "Reasoned"},
                     %{"text" => "untyped"},
                     %{"type" => "text", "text" => "Answer"}
                   ],
                   "stop_reason" => "end_turn"
                 },
                 model
               )

      assert ReqLLM.Response.text(response) == "Answer"
      assert ReqLLM.Response.thinking(response) == "Reasoned"
    end
  end

  defp decode(model, events) do
    Enum.reduce(events, {[], Anthropic.init_stream_state(model)}, fn data, {acc, state} ->
      {chunks, state} = Anthropic.decode_stream_event(event(data), model, state)
      {acc ++ chunks, state}
    end)
  end

  defp start(index, block),
    do: %{"type" => "content_block_start", "index" => index, "content_block" => block}

  defp delta(index, delta),
    do: %{"type" => "content_block_delta", "index" => index, "delta" => delta}

  defp stop(index), do: %{"type" => "content_block_stop", "index" => index}

  defp event(data), do: %{data: data}
end

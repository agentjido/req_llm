defmodule ReqLLM.Providers.Anthropic.ContentBlockOrderTest do
  @moduledoc """
  An assistant turn that holds thinking goes back to the API with its content blocks in the order
  the API returned them, signatures kept: the API refuses a latest assistant turn whose thinking
  block was moved. A turn with no thinking is encoded as it always was.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Anthropic, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.{Context, ResponseBuilder}

  @thinking_1 %{"type" => "thinking", "thinking" => "Plan the query.", "signature" => "sig_1"}
  @text %{"type" => "text", "text" => "Checking the orders."}
  @thinking_2 %{"type" => "thinking", "thinking" => "Now call it.", "signature" => "sig_2"}
  @tool_use %{
    "type" => "tool_use",
    "id" => "toolu_01",
    "name" => "run_query",
    "input" => %{"sql" => "select 1"}
  }

  # What the API sent for a turn the model wrote as thinking, text, thinking, tool_use.
  @interleaved [@thinking_1, @text, @thinking_2, @tool_use]

  defp model do
    {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
    model
  end

  defp encoded_turn(response) do
    [_user, assistant] = Context.encode_request(response.context, model())[:messages]
    assistant
  end

  defp buffered(content) do
    {:ok, response} =
      Anthropic.Response.decode_response(
        %{
          "id" => "msg_01",
          "role" => "assistant",
          "model" => model().id,
          "content" => content,
          "stop_reason" => "tool_use",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
        },
        model()
      )

    %{
      response
      | context: ReqLLM.Context.new([ReqLLM.Context.user("go") | response.context.messages])
    }
  end

  # Each block as the API streams it: a start, deltas, a stop.
  defp events(blocks) do
    blocks
    |> Enum.with_index()
    |> Enum.flat_map(fn {block, index} -> block_events(block, index) end)
  end

  defp block_events(%{"type" => "thinking"} = block, index) do
    [
      start(index, %{"type" => "thinking", "thinking" => "", "signature" => ""}),
      delta(index, %{"type" => "thinking_delta", "thinking" => block["thinking"]}),
      delta(index, %{"type" => "signature_delta", "signature" => block["signature"]}),
      stop(index)
    ]
  end

  defp block_events(%{"type" => "text"} = block, index) do
    {first, second} = String.split_at(block["text"], 5)

    [
      start(index, %{"type" => "text", "text" => ""}),
      delta(index, %{"type" => "text_delta", "text" => first}),
      delta(index, %{"type" => "text_delta", "text" => second}),
      stop(index)
    ]
  end

  defp block_events(%{"type" => "tool_use"} = block, index) do
    json = Jason.encode!(block["input"])
    {first, second} = String.split_at(json, 4)

    [
      start(index, Map.put(block, "input", %{})),
      delta(index, %{"type" => "input_json_delta", "partial_json" => first}),
      delta(index, %{"type" => "input_json_delta", "partial_json" => second}),
      stop(index)
    ]
  end

  defp start(index, block),
    do: %{"type" => "content_block_start", "index" => index, "content_block" => block}

  defp delta(index, delta),
    do: %{"type" => "content_block_delta", "index" => index, "delta" => delta}

  defp stop(index), do: %{"type" => "content_block_stop", "index" => index}

  defp streamed(events, complete? \\ true) do
    terminal = %{"type" => "message_delta", "delta" => %{"stop_reason" => "tool_use"}}
    events = if complete?, do: events ++ [terminal], else: events

    {chunks, state} =
      Enum.reduce(events, {[], Anthropic.init_stream_state(model())}, fn data, {acc, state} ->
        {next, state} = Anthropic.decode_stream_event(%{data: data}, model(), state)
        {acc ++ next, state}
      end)

    {flushed, _state} = Anthropic.flush_stream_state(model(), state)

    {:ok, response} =
      ResponseBuilder.build_response(
        chunks ++ flushed,
        %{finish_reason: :tool_calls},
        context: %ReqLLM.Context{messages: [ReqLLM.Context.user("go")]},
        model: model()
      )

    response
  end

  test "an edited assistant turn encodes its current fields" do
    for response <- [buffered(@interleaved), @interleaved |> events() |> streamed()] do
      edits = [
        %{content: [ContentPart.text("Replacement")]},
        %{reasoning_details: nil},
        %{tool_calls: nil},
        %{content: [ContentPart.text("Replacement")], reasoning_details: nil, tool_calls: nil}
      ]

      for changes <- edits do
        edited = struct!(response.message, changes)
        without_replay = %{edited | metadata: %{}}

        actual = encode_assistant(edited)
        assert actual == encode_assistant(without_replay)

        if map_size(changes) == 3 do
          assert actual == %{role: "assistant", content: "Replacement"}
        end
      end
    end
  end

  defp encode_assistant(message) do
    context = ReqLLM.Context.new([ReqLLM.Context.user("go"), message])
    [_user, assistant] = Context.encode_request(context, model())[:messages]
    assistant
  end

  describe "a buffered turn" do
    test "goes back as thinking, text, thinking and tool_use, in that order, signatures kept" do
      assert %{role: "assistant", content: content} = @interleaved |> buffered() |> encoded_turn()
      assert content == @interleaved
    end

    test "a turn with no thinking is encoded as it was before" do
      response = buffered([@text, @tool_use])

      refute Map.has_key?(response.message.metadata, :anthropic_content_blocks)

      assert %{
               role: "assistant",
               content: [%{type: "text", text: "Checking the orders."}, %{type: "tool_use"}]
             } = encoded_turn(response)
    end

    test "the blocks are on the response's message and its context alike" do
      response = buffered(@interleaved)

      assert response.message.metadata.anthropic_content_blocks == @interleaved
      assert List.last(response.context.messages) == response.message
    end

    test "a redacted thinking block keeps its place" do
      redacted = %{"type" => "redacted_thinking", "data" => "opaque"}
      blocks = [@text, redacted, @tool_use]

      assert %{content: ^blocks} = blocks |> buffered() |> encoded_turn()
    end
  end

  describe "a streamed turn" do
    test "goes back in the order it streamed, its tool input rebuilt from its fragments" do
      response = @interleaved |> events() |> streamed()

      assert response.message.metadata.anthropic_content_blocks == @interleaved
      assert %{content: content} = encoded_turn(response)
      assert content == @interleaved
    end

    test "keeps signed thinking in the context of a tool call with no visible content" do
      blocks = [Map.put(@thinking_1, "thinking", ""), @tool_use]
      response = blocks |> events() |> streamed()

      assert response.message.metadata.anthropic_content_blocks == blocks
      assert List.last(response.context.messages) == response.message
      assert %{content: ^blocks} = encoded_turn(response)
    end

    test "a turn with no thinking keeps no blocks" do
      response = [@text, @tool_use] |> events() |> streamed()

      refute Map.has_key?(response.message.metadata, :anthropic_content_blocks)
    end

    test "a turn with a delta it cannot rebuild keeps no blocks" do
      citation = delta(1, %{"type" => "citations_delta", "citation" => %{"cited_text" => "x"}})
      [first | rest] = events(@interleaved)
      {before_text, after_text} = Enum.split(rest, 4)

      response = streamed([first | before_text] ++ [citation | after_text])

      refute Map.has_key?(response.message.metadata, :anthropic_content_blocks)
    end

    test "a stream that ends before a terminal event keeps no blocks" do
      response = @interleaved |> events() |> streamed(false)

      refute Map.has_key?(response.message.metadata, :anthropic_content_blocks)
    end

    test "a terminal event with an open block keeps no blocks" do
      response = @interleaved |> events() |> List.delete_at(-1) |> streamed()

      refute Map.has_key?(response.message.metadata, :anthropic_content_blocks)
    end

    test "a tool input that is not JSON keeps no blocks" do
      broken = [
        start(0, @thinking_1 |> Map.put("thinking", "")),
        stop(0),
        start(1, Map.put(@tool_use, "input", %{})),
        delta(1, %{"type" => "input_json_delta", "partial_json" => "{\"sql\": "}),
        stop(1)
      ]

      response = streamed(broken)

      refute Map.has_key?(response.message.metadata, :anthropic_content_blocks)
    end
  end

  describe "what the API did to the request's input" do
    @dropped [%{"type" => "thinking_block_dropped", "index" => 0}]

    test "a buffered response keeps it in provider_meta" do
      {:ok, response} =
        Anthropic.Response.decode_response(
          %{
            "id" => "msg_01",
            "role" => "assistant",
            "model" => model().id,
            "content" => [@text],
            "input_transformations" => @dropped,
            "stop_reason" => "end_turn",
            "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
          },
          model()
        )

      assert response.provider_meta["input_transformations"] == @dropped
    end

    test "a streamed one gets it from the message start and from the message delta" do
      start = %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_s",
          "model" => model().id,
          "content" => [],
          "usage" => %{"input_tokens" => 5, "output_tokens" => 1},
          "input_transformations" => @dropped
        }
      }

      stop = %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn", "input_transformations" => @dropped},
        "usage" => %{"output_tokens" => 2}
      }

      for event <- [start, stop] do
        {chunks, _state} =
          Anthropic.decode_stream_event(
            %{data: event},
            model(),
            Anthropic.init_stream_state(model())
          )

        assert Enum.any?(chunks, fn
                 %{
                   type: :meta,
                   metadata: %{provider_meta: %{"input_transformations" => @dropped}}
                 } ->
                   true

                 _chunk ->
                   false
               end)
      end
    end

    test "an empty list is nothing" do
      {chunks, _state} =
        Anthropic.decode_stream_event(
          %{
            data: %{
              "type" => "message_start",
              "message" => %{
                "id" => "m",
                "usage" => %{"input_tokens" => 1},
                "input_transformations" => []
              }
            }
          },
          model(),
          Anthropic.init_stream_state(model())
        )

      refute Enum.any?(
               chunks,
               &match?(%{metadata: %{provider_meta: %{"input_transformations" => _}}}, &1)
             )
    end
  end
end

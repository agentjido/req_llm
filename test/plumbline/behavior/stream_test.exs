defmodule ReqLLM.StreamContractTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @moduletag requirement: "req_llm.stream.I1"

  @tag scenario: "interleaved"
  test "byte boundaries and interleaving preserve both argument objects" do
    args = %{"city" => "Zürich 雪", "units" => ["°C", "°F"]}
    json = Jason.encode!(args)

    expected = [
      %{id: "a", name: "weather", arguments: args},
      %{id: "b", name: "clock", arguments: %{"zone" => "UTC"}}
    ]

    for split <- 1..(byte_size(json) - 1) do
      {first, last} = :erlang.split_binary(json, split)

      acc =
        calls()
        |> ChunkAccumulator.push(fragment(0, first))
        |> ChunkAccumulator.push(fragment(1, ~s({"zone":"UTC"})))
        |> ChunkAccumulator.push(fragment(0, last))

      response = ChunkAccumulator.finalize_tool_calls_for_response(acc)
      assert Enum.map(response, &Map.take(&1, [:id, :name, :arguments])) == expected
      message = ChunkAccumulator.finalize_message(acc)
      assert Enum.map(message.tool_calls, &ToolCall.to_map/1) == expected
    end
  end

  @tag scenario: "truncated"
  test "a broken call cannot consume another call's complete arguments" do
    for {reason, chunks} <- [
          missing_fragments: [],
          json_decode_error: [fragment(0, ~s({"city":))]
        ] do
      acc = Enum.reduce(chunks, calls(), &ChunkAccumulator.push(&2, &1))
      acc = ChunkAccumulator.push(acc, fragment(1, ~s({"zone":"UTC"})))

      assert [
               %{id: "a", metadata: %{error: {:args_lost, ^reason}}},
               %{id: "b", arguments: %{"zone" => "UTC"}}
             ] = ChunkAccumulator.finalize_tool_calls_for_response(acc)
    end
  end

  @tag scenario: "opening_fragment"
  test "a first fragment and a later signature stay with their own tool call" do
    head = %{
      id: "a",
      index: 4,
      raw_arguments: "{",
      invalid_arguments: true,
      unparseable_arguments: true
    }

    acc =
      ChunkAccumulator.new()
      |> ChunkAccumulator.push(StreamChunk.tool_call("weather", %{}, head))
      |> ChunkAccumulator.push(
        StreamChunk.tool_call("clock", %{"zone" => "UTC"}, %{id: "b", index: 1})
      )
      |> ChunkAccumulator.push(
        StreamChunk.meta(%{
          tool_call_metadata: %{index: 4, metadata: %{thought_signature: "sig"}}
        })
      )
      |> ChunkAccumulator.push(fragment(4, ~s("city":"Zürich"})))

    assert [first, second] = ChunkAccumulator.finalize_tool_calls_for_response(acc)

    assert first == %{
             id: "a",
             name: "weather",
             arguments: %{"city" => "Zürich"},
             metadata: %{thought_signature: "sig"}
           }

    assert second == %{id: "b", name: "clock", arguments: %{"zone" => "UTC"}}
  end

  @tag scenario: "non_object"
  test "a non-object JSON value is invalid only on the affected call" do
    acc =
      calls()
      |> ChunkAccumulator.push(fragment(0, "["))
      |> ChunkAccumulator.push(fragment(1, ~s({"zone":"UTC"})))
      |> ChunkAccumulator.push(fragment(0, "42]"))

    assert [bad, good] = ChunkAccumulator.finalize_tool_calls_for_response(acc)
    assert bad.id == "a"

    assert bad.metadata == %{
             invalid_arguments: true,
             raw_arguments: "[42]",
             decoded_arguments: [42]
           }

    assert good == %{id: "b", name: "clock", arguments: %{"zone" => "UTC"}}
  end

  @tag scenario: "mixed_output"
  test "an already executed search stays distinct from the application tool in a mixed stream" do
    image = ContentPart.image("final")
    search = %{"id" => "remote", "index" => 2, "builtin?" => true, "start" => true}
    local = %{"id" => "local", "index" => 0, "start" => true}

    chunks = [
      StreamChunk.thinking("plan"),
      StreamChunk.text("Found "),
      StreamChunk.tool_call("search", %{}, search),
      StreamChunk.tool_call("save", %{}, local),
      StreamChunk.meta(%{"tool_call_args" => %{"index" => 2, "fragment" => ~s({"q":"map"})}}),
      StreamChunk.text("it."),
      StreamChunk.content_part(ContentPart.image("preview"), %{stream_only?: true}),
      StreamChunk.content_part(image),
      StreamChunk.meta(%{
        "tool_call_args" => %{"index" => 0, "fragment" => ~s({"file":"map.png"})}
      })
    ]

    acc =
      ChunkAccumulator.reduce(ChunkAccumulator.new(), Enum.map(chunks, &StreamChunk.validate!/1))

    message = ChunkAccumulator.finalize_message(acc)

    assert message.content == [ContentPart.text("Found it."), image]
    assert ChunkAccumulator.finalize_thinking(acc) == "plan"
    assert [remote, local] = message.tool_calls
    assert remote.id == "remote"
    assert %{state: :provider_executed, arguments: %{"q" => "map"}} = ToolCall.resolve(remote, [])
    refute ToolCall.builtin?(local)

    assert ToolCall.to_map(local) == %{
             id: "local",
             name: "save",
             arguments: %{"file" => "map.png"}
           }
  end

  defp calls do
    ChunkAccumulator.new()
    |> ChunkAccumulator.push(
      StreamChunk.tool_call("weather", %{}, %{id: "a", index: 0, expects_arg_fragments: true})
    )
    |> ChunkAccumulator.push(
      StreamChunk.tool_call("clock", %{}, %{id: "b", index: 1, expects_arg_fragments: true})
    )
  end

  defp fragment(index, bytes) do
    StreamChunk.meta(%{tool_call_args: %{index: index, fragment: bytes}})
  end
end

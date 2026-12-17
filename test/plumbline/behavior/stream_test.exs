defmodule ReqLLM.StreamContractTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @moduletag obligation: "req_llm.stream.I1"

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

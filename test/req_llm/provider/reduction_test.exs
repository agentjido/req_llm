defmodule ReqLLM.Provider.ReductionTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse
  alias ReqLLM.ToolCall

  defmodule OrderedBuilder do
    @behaviour ReqLLM.Provider.ResponseBuilder

    @impl true
    def build_response(chunks, metadata, opts) do
      send(self(), {:build, chunks, metadata, opts})
      DefaultBuilder.build_response(chunks, metadata, opts)
    end
  end

  @model LLMDB.Model.new!(%{provider: :openai, id: "gpt-4o"})
  @context ReqLLM.Context.new([ReqLLM.Context.user("Hi")])

  defp chunks do
    [
      StreamChunk.meta(%{usage: %{input_tokens: 3}}),
      StreamChunk.text("Hel"),
      StreamChunk.thinking("Think"),
      StreamChunk.text("lo"),
      StreamChunk.tool_call("lookup", %{}, %{id: "call_1", index: 0, start: true}),
      StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: "{\"q\":"}}),
      StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: "\"x\"}"}}),
      StreamChunk.meta(%{finish_reason: "tool_calls", terminal?: true}),
      StreamChunk.meta(%{usage: %{output_tokens: 2}, terminal?: true})
    ]
  end

  @metadata %{usage: %{input_tokens: 3, output_tokens: 2}, finish_reason: :tool_calls}

  defp reduction do
    [model: @model, context: @context]
    |> Reduction.new()
    |> Reduction.reduce(chunks())
  end

  test "new/1 starts an open stream value" do
    reduction = Reduction.new()

    assert reduction.source == :stream
    assert reduction.terminal == :open
    assert reduction.chunk_count == 0
    assert Reduction.chunks(reduction) == []
    assert reduction.accumulator == ChunkAccumulator.new()
    assert Reduction.new(source: :buffered).source == :buffered
  end

  test "reduce/2 keeps arrival order and reuses ChunkAccumulator" do
    reduction = reduction()

    assert Reduction.chunks(reduction) == chunks()
    assert reduction.chunk_count == 9
    assert reduction.accumulator == ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks())
    assert Reduction.terminal_positions(reduction) == [7, 8]
    assert Reduction.usage_reports(reduction) == [%{input_tokens: 3}, %{output_tokens: 2}]
    assert reduction.finish_reason == %{raw: nil, carried: "tool_calls", normalized: nil}
  end

  test "push/2 keeps a list item that is not a chunk and the readers ignore it" do
    item = %{type: :content, text: "ignored"}
    reduction = Reduction.push(reduction(), item)

    assert List.last(Reduction.chunks(reduction)) == item
    assert reduction.chunk_count == 10
    assert reduction.accumulator == ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks())
    assert Reduction.terminal_positions(reduction) == [7, 8]
    assert Reduction.usage_reports(reduction) == [%{input_tokens: 3}, %{output_tokens: 2}]
  end

  test "finish/2 records the builder metadata and the terminal state" do
    metadata = %{
      usage: %{input_tokens: 3, output_tokens: 2},
      finish_reason: :tool_calls,
      response_id: "resp_1",
      response_model: "gpt-4o-2024",
      provider_meta: %{"object" => "x"},
      status: 200,
      headers: [{"content-type", "text/event-stream"}]
    }

    finished = Reduction.finish(reduction(), metadata)

    assert finished.metadata == metadata
    assert finished.usage == metadata.usage
    assert finished.usage_source == :stream
    assert finished.response_id == "resp_1"
    assert finished.response_model == "gpt-4o-2024"
    assert finished.provider_meta == %{"object" => "x"}
    assert finished.message_metadata == %{}
    assert finished.http == %{status: 200, headers: metadata.headers}
    assert finished.terminal == :complete
    assert finished.terminal_positions == [7, 8]
    assert finished.usage_reports == [%{input_tokens: 3}, %{output_tokens: 2}]
    assert Reduction.terminal_positions(finished) == [7, 8]
    assert Reduction.usage_reports(finished) == [%{input_tokens: 3}, %{output_tokens: 2}]
    assert finished.finish_reason.carried == "tool_calls"

    refinished = Reduction.finish(finished, Map.put(metadata, :response_id, "resp_2"))
    assert refinished.terminal_positions == [7, 8]
    assert refinished.usage_reports == [%{input_tokens: 3}, %{output_tokens: 2}]
    assert refinished.response_id == "resp_2"

    assert Reduction.finish(Reduction.new(), %{finish_reason: :stop}).finish_reason.carried ==
             :stop

    assert Reduction.finish(Reduction.new(), %{}).usage_source == nil
    assert Reduction.finish(Reduction.new(), %{error: :boom}).terminal == {:error, :boom}
    assert Reduction.finish(Reduction.new(), %{finish_reason: :cancelled}).terminal == :cancelled

    assert Reduction.finish(Reduction.new(), %{finish_reason: :incomplete}).terminal ==
             :incomplete
  end

  test "default assembly counts all chunks and retains only the thinking chunks" do
    stream = Stream.map(chunks(), & &1)
    reduction = DefaultBuilder.reduce_stream(stream, model: @model, context: @context)
    assert reduction.chunk_count == 9
    assert Reduction.chunks(reduction) == [StreamChunk.thinking("Think")]

    finished = Reduction.finish(reduction, @metadata)
    assert {:ok, response} = DefaultBuilder.to_response(finished, [])
    assert Response.text(response) == "Hello"
    assert Response.thinking(response) == "Think"
    assert [%ToolCall{id: "call_1"} = call] = Response.tool_calls(response)
    assert ToolCall.args_map(call) == %{"q" => "x"}
  end

  test "the selected provider builder receives every chunk once in order" do
    {:ok, handle} = StreamResponse.Materialization.start_link(fn -> @metadata end, OrderedBuilder)
    expected = chunks()

    stream = %StreamResponse{
      stream: Stream.map(expected, & &1),
      metadata_handle: handle,
      cancel: fn -> :ok end,
      model: @model,
      context: @context
    }

    assert {:ok, response} = StreamResponse.to_response(stream)
    assert_received {:build, ^expected, metadata, opts}
    assert metadata == @metadata
    assert opts[:context] == @context
    assert opts[:model] == @model
    refute_received {:build, _, _, _}
    assert Response.text(response) == "Hello"
    refute Process.alive?(handle)
  end

  test "builder_response/2 equals the builder called with the same inputs" do
    finished = Reduction.finish(reduction(), @metadata)

    {:ok, expected} =
      DefaultBuilder.build_response(chunks(), @metadata, context: @context, model: @model)

    assert {:ok, response} = Reduction.builder_response(finished, DefaultBuilder)
    assert response.id =~ ~r/^resp_[0-9a-f]{16}$/
    assert %{response | id: expected.id} == expected
  end

  test "to_response/2 of a migrated builder equals builder_response/2" do
    finished = Reduction.finish(reduction(), @metadata)

    for builder <- [DefaultBuilder, ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder] do
      assert {:ok, response} = builder.to_response(finished, [])
      assert {:ok, expected} = Reduction.builder_response(finished, builder)
      assert %{response | id: expected.id} == expected
    end
  end

  test "builder_response/2 returns the error of an error terminal state" do
    finished = Reduction.finish(reduction(), %{error: :closed})
    assert Reduction.builder_response(finished, DefaultBuilder) == {:error, :closed}
  end

  test "finish/2 preserves arrival order across many terminal positions and usage reports" do
    many_chunks =
      Enum.flat_map(1..5, fn n ->
        [
          StreamChunk.meta(%{usage: %{step: n}}),
          StreamChunk.meta(%{terminal?: true})
        ]
      end)

    finished =
      [model: @model, context: @context]
      |> Reduction.new()
      |> Reduction.reduce(many_chunks)
      |> Reduction.finish(%{finish_reason: :stop})

    assert finished.terminal_positions == [1, 3, 5, 7, 9]
    assert finished.usage_reports == Enum.map(1..5, &%{step: &1})
  end

  test "Google.ResponseBuilder.build_response/3 accepts any Enumerable of chunks" do
    google_model = LLMDB.Model.new!(%{provider: :google, id: "gemini-2.5-flash"})

    google_chunks = [
      StreamChunk.thinking("Step 1", %{signature: "sig_1"}),
      StreamChunk.text("Hel", %{thought_signature: "txt_sig"}),
      StreamChunk.text("lo"),
      StreamChunk.tool_call("lookup", %{"q" => "elixir"}, %{id: "fc_1"})
    ]

    metadata = %{finish_reason: :stop, finish_reason_raw: "STOP"}
    opts = [context: @context, model: google_model]

    stream_input = Stream.map(google_chunks, & &1)

    assert {:ok, from_list} =
             ReqLLM.Providers.Google.ResponseBuilder.build_response(google_chunks, metadata, opts)

    assert {:ok, from_stream} =
             ReqLLM.Providers.Google.ResponseBuilder.build_response(stream_input, metadata, opts)

    assert %{from_stream | id: from_list.id} == from_list
    assert from_stream.finish_reason == :tool_calls
    assert from_stream.provider_meta["finish_reason_raw"] == "STOP"
  end
end

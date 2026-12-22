defmodule ReqLLM.StreamResponse.EventFinishReasonTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamEvent
  alias ReqLLM.StreamResponse
  alias ReqLLM.StreamResponse.MetadataHandle

  defp stream_response(stream, metadata) do
    {:ok, metadata_handle} = MetadataHandle.start_link(fn -> metadata end)

    %StreamResponse{
      stream: stream,
      metadata_handle: metadata_handle,
      cancel: fn -> :ok end,
      model: %LLMDB.Model{provider: :test, id: "test-model"},
      context: Context.new([Context.system("Test")])
    }
  end

  defp terminal_event(finish_reason) do
    []
    |> stream_response(%{finish_reason: finish_reason})
    |> StreamResponse.events()
    |> Enum.to_list()
    |> List.last()
  end

  test "normalizes provider finish reason strings to the canonical set" do
    expected = %{
      "stop" => :stop,
      "completed" => :stop,
      "end_turn" => :stop,
      "tool_calls" => :tool_calls,
      "tool_use" => :tool_calls,
      "length" => :length,
      "max_tokens" => :length,
      "max_output_tokens" => :length,
      "content_filter" => :content_filter,
      "incomplete" => :incomplete,
      "something_new" => :unknown
    }

    for {wire, canonical} <- expected do
      assert %StreamEvent{type: :finish, data: %{finish_reason: ^canonical}} =
               terminal_event(wire)
    end
  end

  test "normalizes provider finish reason atoms and rejects other terms" do
    expected = %{
      tool_use: :tool_calls,
      completed: :stop,
      end_turn: :stop,
      max_tokens: :length,
      max_output_tokens: :length,
      incomplete: :incomplete,
      refusal: :unknown
    }

    for {reason, canonical} <- expected do
      assert %StreamEvent{type: :finish, data: %{finish_reason: ^canonical}} =
               terminal_event(reason)
    end

    assert %StreamEvent{type: :finish, data: %{finish_reason: :unknown}} = terminal_event(42)
  end

  test "turns error and cancelled finish strings into their terminal event types" do
    assert %StreamEvent{type: :error, data: %{finish_reason: :error}} = terminal_event("error")

    assert %StreamEvent{type: :cancelled, data: %{finish_reason: :cancelled}} =
             terminal_event("cancelled")
  end

  test "passes values that are not stream chunks through as provider events" do
    response = stream_response([StreamChunk.text("a"), {:raw, "frame"}], %{finish_reason: :stop})

    assert [
             %StreamEvent{type: :start},
             %StreamEvent{type: :text_delta, data: "a"},
             %StreamEvent{type: :provider_event, data: {:raw, "frame"}},
             %StreamEvent{type: :finish, data: %{finish_reason: :stop}}
           ] = Enum.to_list(StreamResponse.events(response))
  end

  test "reports chunks without a dedicated projection as provider events" do
    chunk = StreamChunk.content_part(ContentPart.text("inline"), %{part: 1})
    response = stream_response([chunk], %{finish_reason: :stop})

    assert [
             %StreamEvent{type: :start},
             %StreamEvent{type: :provider_event, data: data},
             %StreamEvent{type: :finish}
           ] = Enum.to_list(StreamResponse.events(response))

    assert data.type == :content_part
    assert data.content_part.text == "inline"
    assert data.metadata == %{part: 1}
  end

  test "turns an exit from the underlying stream into one terminal error" do
    stream =
      Stream.resource(
        fn -> 0 end,
        fn
          0 -> {[StreamChunk.text("partial")], 1}
          1 -> exit(:upstream_down)
        end,
        fn _state -> :ok end
      )

    events = stream |> stream_response(%{}) |> StreamResponse.events() |> Enum.to_list()

    assert Enum.map(events, & &1.type) == [:start, :text_delta, :error]
    assert List.last(events).data == :upstream_down
  end

  test "finish_reason/1 reports unrecognized metadata values as :unknown" do
    for reason <- [:unknown, :refusal, "unknown", "something_new"] do
      assert [] |> stream_response(%{finish_reason: reason}) |> StreamResponse.finish_reason() ==
               :unknown
    end

    assert [] |> stream_response(%{finish_reason: 42}) |> StreamResponse.finish_reason() == nil
  end
end

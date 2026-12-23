defmodule ReqLLM.Providers.Anthropic.ThinkingProgressTest do
  @moduledoc """
  Claude sends empty thinking deltas while it thinks with no words to show. They
  count as progress for the stream timeouts and add nothing to the response.
  """

  use ExUnit.Case, async: true

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.StreamServer

  @empty_delta %{
    "type" => "content_block_delta",
    "index" => 0,
    "delta" => %{"type" => "thinking_delta", "thinking" => ""}
  }

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  test "empty thinking deltas keep a stream open past the idle timeout" do
    server = start_anthropic_server(stream_idle_timeout: 600)
    send_events(server, opening())

    for _ <- 1..4 do
      Process.sleep(200)
      send_events(server, [@empty_delta])
    end

    send_events(server, closing())

    assert {:ok, %{finish_reason: :stop} = metadata} = StreamServer.await_metadata(server, 1_000)
    refute Map.has_key?(metadata, :error)

    assert server |> chunks() |> Enum.filter(&(&1.type == :content)) |> Enum.map_join(& &1.text) ==
             "Done"
  end

  test "pings do not keep a stream open past the idle timeout" do
    server = start_anthropic_server(stream_idle_timeout: 300)
    send_events(server, opening())

    for _ <- 1..5 do
      Process.sleep(100)
      send_events(server, [%{"type" => "ping"}])
    end

    # A stream the pings had kept open would finish normally on these.
    send_events(server, closing())

    assert {:ok, metadata} = StreamServer.await_metadata(server, 1_000)
    assert %ReqLLM.Error.API.Timeout{kind: :stream_idle} = metadata.error
  end

  test "empty thinking deltas leave the chunks and the metadata as they were" do
    assert run(opening() ++ [@empty_delta, @empty_delta] ++ closing()) ==
             run(opening() ++ closing())
  end

  defp run(events) do
    server = start_anthropic_server([])
    send_events(server, events)
    {:ok, metadata} = StreamServer.await_metadata(server, 1_000)
    {chunks(server), metadata}
  end

  defp start_anthropic_server(opts) do
    model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")
    server = start_server([provider_mod: Anthropic, model: model] ++ opts)
    _task = mock_http_task(server)
    :ok = StreamServer.set_telemetry_context(server, nil)
    server
  end

  defp send_events(server, events) do
    Enum.each(events, fn event ->
      StreamServer.http_event(server, {:data, "data: #{Jason.encode!(event)}\n\n"})
    end)
  end

  defp chunks(server) do
    case StreamServer.next(server, 1_000) do
      {:ok, chunk} -> [chunk | chunks(server)]
      :halt -> []
    end
  end

  defp opening do
    [
      %{
        "type" => "message_start",
        "message" => %{"id" => "msg_1", "usage" => %{"input_tokens" => 10}}
      },
      %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "thinking", "thinking" => "", "signature" => ""}
      }
    ]
  end

  defp closing do
    [
      %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "signature_delta", "signature" => "sig"}
      },
      %{"type" => "content_block_stop", "index" => 0},
      %{
        "type" => "content_block_start",
        "index" => 1,
        "content_block" => %{"type" => "text", "text" => ""}
      },
      %{
        "type" => "content_block_delta",
        "index" => 1,
        "delta" => %{"type" => "text_delta", "text" => "Done"}
      },
      %{"type" => "content_block_stop", "index" => 1},
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn"},
        "usage" => %{"output_tokens" => 5}
      },
      %{"type" => "message_stop"}
    ]
  end
end

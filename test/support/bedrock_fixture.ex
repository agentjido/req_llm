defmodule ReqLLM.Test.BedrockFixture do
  @moduledoc """
  Replay unsigned Bedrock exchanges through the public BidiStream client.
  Supply the model ID and an ordered WireSession document for one session.
  """
  use GenServer

  alias ReqLLM.Bedrock.BidiStream
  alias ReqLLM.Test.WireSession

  def replay(model_id, doc, callback) do
    frames = WireSession.decode!(doc, "amazon_bedrock:" <> model_id, "http2_duplex")
    {:ok, pid} = GenServer.start_link(__MODULE__, frames)

    try do
      result = callback.(%BidiStream.Conn{pid: pid, model_id: model_id})
      unless GenServer.call(pid, :consumed), do: raise("Unconsumed Bedrock frames")
      result
    after
      GenServer.stop(pid)
    end
  end

  @impl true
  def init(frames), do: {:ok, advance(frames, %BidiStream{})}

  @impl true
  def handle_call({:send_event, event}, _, {[{"client", "binary", frame} | rest], stream} = state) do
    case BidiStream.decode_inbound(frame) do
      {[^event], ""} -> {:reply, :ok, advance(rest, stream)}
      _ -> {:reply, {:error, :fixture_mismatch}, state}
    end
  end

  def handle_call({:send_event, _}, _, state), do: {:reply, {:error, :unexpected_send}, state}

  def handle_call({:next_event, _}, _, {frames, stream} = state) do
    case :queue.out(stream.queue) do
      {{:value, event}, queue} -> {:reply, {:ok, event}, {frames, %{stream | queue: queue}}}
      {:empty, _} when frames != [] -> {:reply, {:error, :expected_send}, state}
      {:empty, _} when stream.buffer != "" -> {:reply, {:error, :incomplete_frame}, state}
      {:empty, _} -> {:reply, :halt, state}
    end
  end

  def handle_call(:consumed, _, {frames, stream} = state) do
    done = frames == [] and stream.buffer == "" and :queue.is_empty(stream.queue)
    {:reply, done, state}
  end

  defp advance([{"server", "binary", chunk} | rest], stream) do
    {:noreply, stream} = BidiStream.handle_info({:http2_duplex, self(), {:data, chunk}}, stream)
    advance(rest, stream)
  end

  defp advance(frames, stream), do: {frames, stream}
end

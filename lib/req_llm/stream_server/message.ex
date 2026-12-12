defmodule ReqLLM.StreamServer.Message do
  @moduledoc false

  alias ReqLLM.Provider.ChunkAccumulator

  @doc false
  @spec push(ChunkAccumulator.t(), ReqLLM.StreamChunk.t() | nil) :: ChunkAccumulator.t()
  def push(msg_acc, nil), do: msg_acc
  def push(msg_acc, chunk), do: ChunkAccumulator.push_message(msg_acc, chunk)

  @doc false
  @spec finalize_metadata(map(), ChunkAccumulator.t() | nil) :: map()
  def finalize_metadata(metadata, nil), do: metadata

  def finalize_metadata(metadata, message_acc) do
    case ChunkAccumulator.finalize_message(message_acc) do
      nil -> metadata
      message -> Map.put(metadata, :message, message)
    end
  end
end

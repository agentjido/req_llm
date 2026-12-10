defmodule ReqLLM.StreamServer.Message do
  @moduledoc false

  alias ReqLLM.Provider.ChunkAccumulator

  @doc false
  @spec push(ChunkAccumulator.t(), ReqLLM.StreamChunk.t() | nil) :: ChunkAccumulator.t()
  def push(msg_acc, public_chunk) do
    case public_chunk do
      nil -> msg_acc
      chunk -> ChunkAccumulator.push(msg_acc, chunk)
    end
  end

  # Synthesizes a partial assistant `%Message{}` from the accumulated stream
  # chunks for OTel content capture (`gen_ai.output.messages`). The canonical
  # response message — with reasoning_details, provider metadata, and object
  # extraction — is still built by `ReqLLM.Provider.Defaults.ResponseBuilder`
  # from the full chunk list. Reasoning is intentionally `nil` here because
  # OTel content capture redacts reasoning text anyway.
  @doc false
  @spec finalize_metadata(map(), ChunkAccumulator.t()) :: map()
  def finalize_metadata(metadata, message_acc) do
    case ChunkAccumulator.finalize_message(message_acc) do
      nil -> metadata
      message -> Map.put(metadata, :message, message)
    end
  end
end

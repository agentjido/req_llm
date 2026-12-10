defmodule ReqLLM.StreamServer.Decode do
  @moduledoc false

  alias ReqLLM.Streaming.Decoder

  require Logger

  @doc false
  @spec decode(binary(), Decoder.t()) :: {[ReqLLM.StreamChunk.t()], boolean(), Decoder.t()}
  def decode(chunk, decoder) do
    case Decoder.decode(chunk, decoder) do
      {:ok, chunks, terminated?, decoder} ->
        {chunks, terminated?, decoder}

      {:error, reason, decoder} ->
        Logger.warning("Protocol parse error: #{inspect(reason)}")
        {[], false, decoder}
    end
  end
end

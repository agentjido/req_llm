defmodule ReqLLM.Response.Stream do
  @moduledoc """
  Stream processing utilities for ReqLLM responses.

  Summarizes streams of `ReqLLM.StreamChunk` values into accumulated text,
  thinking, content parts, tool calls, finish reason, and usage metadata.
  """

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Provider.FinishReason

  @typedoc """
  Summary of accumulated stream data.

  Contains all the extracted content from a stream of chunks, suitable for
  building responses or classifying stream results.
  """
  @type summary :: %{
          text: String.t(),
          thinking: String.t(),
          content_parts: [ContentPart.t()],
          tool_calls: [map()],
          finish_reason: atom() | nil,
          usage: map() | nil
        }

  @doc """
  Summarize a stream of chunks into accumulated data.

  Processes all chunks and returns a map with:
  - `text` - Accumulated text content
  - `thinking` - Accumulated thinking/reasoning content
  - `content_parts` - Complete multimodal content parts
  - `tool_calls` - List of reconstructed tool calls with merged argument fragments
  - `finish_reason` - The finish reason from metadata chunks (normalized to atom)
  - `usage` - Token usage statistics from metadata chunks

  Delegates accumulation to `ReqLLM.Provider.ChunkAccumulator` so the
  streaming chunk reducer stays a single source of truth.

  ## Examples

      chunks = Enum.to_list(stream_response.stream)
      summary = ReqLLM.Response.Stream.summarize(chunks)
      summary.text        #=> "Hello, world!"
      summary.tool_calls  #=> [%{id: "call_123", name: "get_weather", arguments: %{...}}]

  """
  @spec summarize(Enumerable.t()) :: summary()
  def summarize(chunks) do
    chunks_list = if is_list(chunks), do: chunks, else: Enum.to_list(chunks)
    acc = ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks_list)

    %{
      text: ChunkAccumulator.finalize_text(acc),
      thinking: ChunkAccumulator.finalize_thinking(acc),
      content_parts: ChunkAccumulator.finalize_content_parts(acc),
      tool_calls: ChunkAccumulator.finalize_tool_calls_for_response(acc),
      finish_reason:
        FinishReason.normalize(:chunk_metadata, ChunkAccumulator.finalize_finish_reason(acc)),
      usage: ChunkAccumulator.finalize_usage(acc)
    }
  end
end

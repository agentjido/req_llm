defmodule ReqLLM.Test.StreamResponseHelpers do
  @moduledoc "Stream responses for provider materialization tests."

  alias ReqLLM.Context
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse
  alias ReqLLM.StreamResponse.MetadataHandle
  alias ReqLLM.ToolCall

  def argument_fragment(index, text) do
    StreamChunk.meta(%{tool_call_args: %{index: index, fragment: text}})
  end

  def stream_response(model, chunks, metadata, context \\ Context.new()) do
    {:ok, handle} = MetadataHandle.start_link(fn -> metadata end)

    %StreamResponse{
      stream: chunks,
      metadata_handle: handle,
      cancel: fn -> :ok end,
      model: model,
      context: context
    }
  end

  def semantic_projection(response) do
    %{
      text: Response.text(response),
      thinking: Response.thinking(response),
      tool_calls: Enum.map(Response.tool_calls(response), &ToolCall.to_map/1),
      reasoning_details: response.message.reasoning_details,
      object: response.object,
      usage: response.usage,
      finish_reason: response.finish_reason,
      provider_meta: response.provider_meta
    }
  end
end

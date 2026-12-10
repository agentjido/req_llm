defmodule ReqLLM.Provider.ObjectExtraction do
  @moduledoc false

  # Structured object extraction shared by provider decoders.
  #
  # `put_tool_call_object/2` sets `Response.object` from the arguments of the
  # first `structured_output` tool call, decoded with `ReqLLM.JSON.decode/2`
  # and the given options (for example `json_repair: false`). It returns `nil`
  # when no such tool call exists or its arguments do not decode. JSON text
  # content is not read.

  alias ReqLLM.Response
  alias ReqLLM.ToolCall

  @structured_output_tool "structured_output"

  @spec put_tool_call_object(Response.t(), keyword() | map()) :: Response.t()
  def put_tool_call_object(response, opts) do
    %{response | object: tool_call_object(response, opts)}
  end

  @spec tool_call_object(Response.t(), keyword() | map()) :: term()
  def tool_call_object(response, opts) do
    response
    |> Response.tool_calls()
    |> ToolCall.find_args(@structured_output_tool, opts)
  end
end

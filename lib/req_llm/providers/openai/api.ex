defmodule ReqLLM.Providers.OpenAI.API do
  @moduledoc """
  Behaviour for OpenAI API endpoint drivers.

  Defines the contract for modules that implement OpenAI API-specific request/response handling.
  The OpenAI provider uses this behaviour to support multiple API endpoints with different
  request/response formats.

  ## Implementations

  - `ReqLLM.Providers.OpenAI.ChatAPI` - Chat Completions API (`/v1/chat/completions`)
  - `ReqLLM.Providers.OpenAI.ResponsesAPI` - Responses API (`/v1/responses`)
  - `ReqLLM.Providers.OpenAI.ImagesAPI` - Images API (`/v1/images/generations`,
    `/v1/images/edits`)

  ## Callbacks

  - `path/0` - Returns the default API endpoint path
  - `path/1` - Optionally returns a non-default API endpoint path (e.g. edits endpoint for images)
  - `build_body/4` - Builds the request body map for a given operation, model, input, and options
  - `decode_response/2` - Parses `ReqLLM.HTTP.Response` structs into ReqLLM structures
  - `decode_stream_event/2` - Decodes server-sent events for streaming
  - `attach_websocket_stream/3` - Optionally builds WebSocket session metadata
  """

  @callback path() :: String.t()
  @callback path(:edit) :: String.t()
  @callback build_body(atom(), LLMDB.Model.t(), term(), keyword()) ::
              map() | {:ok, map()} | {:error, Exception.t()}
  @callback decode_response(ReqLLM.HTTP.Request.t(), ReqLLM.HTTP.Response.t()) ::
              {:ok, term()} | {:error, Exception.t()}
  @callback decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  @callback attach_websocket_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
              {:ok, map()} | {:error, Exception.t()}

  @doc "Builds a Finch request for an HTTP stream without sending it."
  @callback attach_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
              {:ok, Finch.Request.t()} | {:error, term()}

  @optional_callbacks attach_stream: 4, path: 1, attach_websocket_stream: 3
end

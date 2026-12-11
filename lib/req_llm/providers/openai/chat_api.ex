defmodule ReqLLM.Providers.OpenAI.ChatAPI do
  @moduledoc """
  OpenAI Chat Completions API driver.

  Implements the `ReqLLM.Providers.OpenAI.API` behaviour for OpenAI's Chat Completions endpoint.

  ## Endpoint

  `/v1/chat/completions`

  ## Supported Models

  - GPT-4 family: gpt-4o, gpt-4-turbo, gpt-4
  - GPT-3.5 family: gpt-3.5-turbo
  - Embedding models: text-embedding-3-small, text-embedding-3-large, text-embedding-ada-002
  - Other chat-based models with `"api": "chat"` metadata

  ## Capabilities

  - **Streaming**: Full SSE support with usage tracking via `stream_options`
  - **Tools**: Function calling with tool_choice format conversion
  - **Embeddings**: Dimension and encoding format control
  - **Multi-modal**: Text and image inputs
  - **Token limits**: Automatic handling of max_tokens vs max_completion_tokens

  ## Encoding Specifics

  - Converts internal `tool_choice` format to OpenAI's function-based format
  - Adds `stream_options: {include_usage: true}` for streaming usage metrics
  - Handles reasoning model parameter requirements (max_completion_tokens)
  - Supports embedding-specific options (dimensions, encoding_format)

  ## Decoding

  Uses default OpenAI Chat Completions response format:
  - Standard message structure with role/content
  - Tool calls in OpenAI's native format
  - Usage metrics: input_tokens, output_tokens, total_tokens
  """
  @behaviour ReqLLM.Providers.OpenAI.API

  require ReqLLM.Debug, as: Debug

  alias ReqLLM.HTTP.Request, as: HTTPRequest
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Providers.OpenAI.ChatAPI.Request

  @impl true
  def path, do: "/chat/completions"

  @impl true
  def build_body(operation, %LLMDB.Model{} = model, input, opts) do
    model_name = model.provider_model_id || model.id
    opts_with_model = Keyword.put(opts, :req_llm_model, model)

    enhanced_body =
      Request.build_body(input, model_name, opts_with_model, operation)
      |> ReqLLM.Schema.apply_property_ordering()

    Debug.dbug(
      fn -> "OpenAI ChatAPI request body: #{Jason.encode!(enhanced_body, pretty: true)}" end,
      component: :provider
    )

    enhanced_body
  end

  @impl true
  def decode_response(%HTTPRequest{} = request, %HTTPResponse{} = response) do
    ReqLLM.Provider.Defaults.default_decode_response(request, response)
  end

  @impl true
  def decode_stream_event(event, model) do
    chunks = ReqLLM.Provider.Defaults.default_decode_stream_event(event, model)

    case event do
      %{data: %{"service_tier" => tier}} ->
        [ReqLLM.StreamChunk.meta(%{provider_meta: %{"service_tier" => tier}}) | chunks]

      _ ->
        chunks
    end
  end
end

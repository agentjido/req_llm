defmodule ReqLLM.Providers.GoogleVertex.Gemini do
  @moduledoc """
  Gemini model family support for Google Vertex AI.

  Handles Gemini models (gemini-2.5-flash, gemini-2.5-pro, etc.) on Google Vertex AI.

  This module acts as a thin adapter between Vertex AI's GCP infrastructure
  and Google's native Gemini format. It delegates to the native Google provider
  for all format conversion, with one critical difference: Vertex AI Gemini API
  is stricter and requires sanitizing function call IDs.

  ## Critical Quirks

  Vertex AI Gemini has stricter validation than the direct Google API:

  1. Rejects the "id" field in functionCall parts - we strip these IDs

  ## Features

  - Extended thinking/reasoning via `google_thinking_budget`
  - Context caching (90% discount on cached tokens!)
  - Google Search grounding via `google_grounding: %{enable: true}`
  - URL context via `google_url_context: true`
  - All standard Gemini options (safety settings, etc.)
  """

  alias ReqLLM.Provider.Utils
  alias ReqLLM.Providers.Google

  @doc """
  Formats a ReqLLM context into Gemini request format for Vertex AI.

  Delegates to the native Google provider's encoding logic, then applies
  shared tool call ID compatibility policy.
  """
  def format_request(model_id, context, opts) do
    {provider_opts, rest} = Keyword.pop(opts, :provider_options, [])
    provider_model = Keyword.get(opts, :provider_model)
    operation = opts[:operation] || :chat

    encoder_opts =
      rest
      |> Keyword.merge(provider_opts)
      |> Keyword.put(:context, context)
      |> Keyword.put(:model, model_id)
      |> Keyword.put(:google_api_type, :generate_content)

    body =
      operation
      |> Google.build_body(provider_model || model_id, context, encoder_opts)
      |> Utils.stringify_keys_deep()

    ReqLLM.ToolCallIdCompat.apply_body(
      ReqLLM.Providers.GoogleVertex,
      operation,
      provider_model || %{id: model_id, provider_model_id: model_id, provider: :google_vertex},
      body,
      opts
    )
  end

  @doc """
  Parses a Gemini response from Vertex AI into ReqLLM format.

  Delegates to the native Google provider's response parsing logic.
  """
  def parse_response(body, model, opts) do
    operation = opts[:operation]
    context = opts[:context] || %ReqLLM.Context{messages: []}
    model_id = model.provider_model_id || model.id || model.model
    google_model = LLMDB.Model.new!(%{id: model_id, provider: :google})

    request_options =
      opts
      |> Map.new()
      |> Map.merge(%{
        context: context,
        model: model_id,
        operation: operation,
        stream: false
      })

    Google.decode_body(body, google_model,
      operation: operation,
      context: context,
      request_options: request_options
    )
  end

  @doc """
  Extracts usage information from Gemini response.

  Gemini responses include usageMetadata with token counts including cached tokens.
  """
  def extract_usage(body, model) do
    Google.extract_usage(body, model)
  end

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Gemini uses the same SSE format as the native Google provider.
  """
  def decode_stream_event(event, model) do
    Google.decode_stream_event(event, model)
  end

  @doc false
  @spec resolved_reasoning_contract() :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract, do: :google_budget
end

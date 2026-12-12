defmodule ReqLLM.Providers.GoogleVertex.OpenAICompat do
  @moduledoc """
  OpenAI-compatible model family support for Google Vertex AI.

  Handles third-party MaaS (Model-as-a-Service) models on Vertex AI that use
  the OpenAI Chat Completions API format.

  Currently supports:
  - GLM models (zai-org/glm-4.7-maas)
  - OpenAI OSS models (openai/gpt-oss-120b-maas, openai/gpt-oss-20b-maas)
  - Other future MaaS models using OpenAI-compatible format

  These models are accessed via Vertex AI's `endpoints/openapi/chat/completions`
  endpoint and use standard OpenAI Chat Completions request/response format.
  The model ID (e.g., `zai-org/glm-4.7-maas`) is included in the request body.
  """

  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.ObjectExtraction
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  @doc """
  Formats a ReqLLM context into OpenAI Chat Completions request format.

  Uses the standard OpenAI-compatible body builder from Provider.Defaults.
  """
  def format_request(model_id, context, opts) do
    model =
      case Keyword.get(opts, :provider_model) do
        %LLMDB.Model{} = provider_model -> %{provider_model | id: model_id}
        _other -> LLMDB.Model.new!(%{id: model_id, provider: :google_vertex})
      end

    AdapterHelpers.format_chat_request(model, context, opts)
  end

  @doc """
  Parses OpenAI Chat Completions response from Vertex AI into ReqLLM format.

  Returns `{:error, %ReqLLM.Error.API.Request{}}` for responses containing
  an `"error"` key. Otherwise delegates to Provider.Defaults for standard
  OpenAI response decoding.
  """
  def parse_response([body], model, opts) when is_map(body) do
    parse_response(body, model, opts)
  end

  def parse_response(%{"error" => _} = body, %LLMDB.Model{} = _model, _opts) do
    {status, reason} = extract_api_error(body)

    {:error,
     ReqLLM.Error.API.Request.exception(
       status: status,
       reason: reason,
       response_body: body
     )}
  end

  def parse_response(body, %LLMDB.Model{} = model, opts) when is_map(body) do
    {:ok, response} = Defaults.decode_response_body_openai_format(body, model)

    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    final_response =
      if opts[:operation] == :object do
        ObjectExtraction.put_tool_call_object(merged_response, opts)
      else
        merged_response
      end

    {:ok, final_response}
  end

  @doc """
  Extracts usage metadata from the response body.

  OpenAI-compatible format has standard usage field.
  """
  def extract_usage(body, model) do
    Defaults.default_extract_usage(body, model)
  end

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Uses the standard OpenAI SSE format decoder from Provider.Defaults.
  """
  def decode_stream_event(event, model) do
    Defaults.default_decode_stream_event(event, model)
  end

  defp extract_api_error(%{"error" => %{"message" => message, "code" => code}})
       when is_binary(message) and is_integer(code) do
    {code, message}
  end

  defp extract_api_error(%{"error" => %{"message" => message}}) when is_binary(message) do
    {nil, message}
  end

  defp extract_api_error(%{"error" => %{"code" => code}}) when is_integer(code) do
    {code, "API error (code: #{code})"}
  end

  defp extract_api_error(%{"error" => message}) when is_binary(message) do
    {nil, message}
  end

  defp extract_api_error(%{"error" => _}) do
    {nil, "Unknown API error"}
  end
end

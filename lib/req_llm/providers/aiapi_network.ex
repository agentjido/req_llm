defmodule ReqLLM.Providers.AIAPINetwork do
  @moduledoc """
  AI API (aiapi.network) provider using the OpenAI-compatible Chat Completions API.

  AI API is a hosted, prepaid API for models from several labs, at
  `https://api.aiapi.network/v1`. It is not AI/ML API (aimlapi.com).
  This provider reuses ReqLLM's OpenAI-compatible request, response, and streaming
  defaults. Use model IDs as AI API lists them, without a vendor prefix, such as
  `deepseek-v4.1-flash`. `GET https://api.aiapi.network/v1/models` lists the models.
  ReqLLM logs an unverified-model warning for IDs outside the LLMDB catalog.

  ## Configuration

      AI_API_KEY=your-api-key

  ReqLLM sends the API key as a bearer token.

  ## Examples

      ReqLLM.generate_text("aiapi_network:deepseek-v4.1-flash", "Hello!", max_tokens: 256)

      ReqLLM.stream_text("aiapi_network:glm-5.3-flash", "Tell me a story", max_tokens: 512)
  """

  use ReqLLM.Provider,
    id: :aiapi_network,
    default_base_url: "https://api.aiapi.network/v1",
    default_env_key: "AI_API_KEY"

  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Utils

  @provider_schema []
  @supported_operations [:chat, :object]

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts)
      when operation in @supported_operations do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(@supported_operations)}"
     )}
  end

  @impl ReqLLM.Provider
  def build_body(request) do
    request
    |> encode_messages()
    |> Defaults.default_build_body()
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
    |> Utils.maybe_put_skip(:reasoning_effort, request.options[:reasoning_effort], [:default])
  end

  defp encode_messages(%{options: %{context: %ReqLLM.Context{} = context} = opts} = request) do
    encoded =
      Defaults.encode_context_to_openai_format(context, opts[:model],
        encode_reasoning_details?: true,
        encode_video_urls?: true
      )

    %{request | options: opts |> Map.delete(:context) |> Map.merge(encoded)}
  end

  defp encode_messages(request), do: request
end

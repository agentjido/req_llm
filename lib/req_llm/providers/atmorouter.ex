defmodule ReqLLM.Providers.AtmoRouter do
  @moduledoc """
  AtmoRouter provider using the OpenAI-compatible Chat Completions API.

  AtmoRouter is a prepaid LLM gateway at `https://atmorouter.dev/v1`.
  This provider reuses ReqLLM's OpenAI-compatible request, response, and streaming
  defaults. Model IDs include a route prefix, such as `zai/glm-5.4` or
  `ds/deepseek-flash`. `GET https://atmorouter.dev/v1/models` lists the models.
  ReqLLM logs an unverified-model warning for IDs outside the LLMDB catalog.

  ## Configuration

      ATMOROUTER_API_KEY=your-atmorouter-api-key

  ReqLLM sends the API key as a bearer token.

  ## Examples

      ReqLLM.generate_text("atmorouter:zai/glm-5.4", "Hello!", max_tokens: 256)

      ReqLLM.stream_text("atmorouter:ds/deepseek-flash", "Tell me a story", max_tokens: 512)
  """

  use ReqLLM.Provider,
    id: :atmorouter,
    default_base_url: "https://atmorouter.dev/v1",
    default_env_key: "ATMOROUTER_API_KEY"

  alias ReqLLM.Provider.Defaults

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
end

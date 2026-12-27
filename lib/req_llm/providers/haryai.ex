defmodule ReqLLM.Providers.HaryAI do
  @moduledoc """
  HaryAI provider using the OpenAI-compatible Chat Completions API.

  HaryAI is a third-party gateway at `https://api.haryai.com/v1` for chat models
  from several vendors, so this provider reuses ReqLLM's OpenAI-compatible request,
  response, and streaming defaults. Model IDs have no vendor prefix, for example
  `deepseek-flash` or `claude-sonnet-5-6`. `GET https://api.haryai.com/v1/models`
  lists them and needs an API key.
  An ID that is not in LLMDB yet still works; ReqLLM logs an unverified-model warning.

  ## Configuration

      HARYAI_API_KEY=your-haryai-api-key

  Create a key at https://haryai.com/en/dashboard (docs: https://haryai.com/en/docs/api).

  ## Examples

      ReqLLM.generate_text("haryai:deepseek-flash", "Hello!", max_tokens: 256)

      ReqLLM.stream_text("haryai:deepseek-flash", "Tell me a story", max_tokens: 512)
  """

  use ReqLLM.Provider,
    id: :haryai,
    default_base_url: "https://api.haryai.com/v1",
    default_env_key: "HARYAI_API_KEY"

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

defmodule ReqLLM.Providers.Straitly do
  @moduledoc """
  Straitly provider using the OpenAI-compatible Chat Completions API.

  Straitly is a paid LLM gateway, billed from prepaid credits, at
  `https://api.straitly.ai/v1`.
  This provider reuses ReqLLM's OpenAI-compatible request, response, and streaming
  defaults. Use model IDs as Straitly lists them. Some have a vendor prefix, such as
  `deepseek/deepseek-v4-1-flash`, and some do not, such as `claude-sonnet-5-5`.
  `GET https://api.straitly.ai/v1/models` lists the models.
  ReqLLM logs an unverified-model warning for IDs outside the LLMDB catalog.

  ## Configuration

      STRAITLY_API_KEY=your-straitly-api-key

  ReqLLM sends the API key as a bearer token.

  ## Examples

      ReqLLM.generate_text("straitly:claude-sonnet-5-5", "Hello!", max_tokens: 256)

      ReqLLM.stream_text("straitly:deepseek/deepseek-v4-1-flash", "Tell me a story", max_tokens: 512)
  """

  use ReqLLM.Provider,
    id: :straitly,
    default_base_url: "https://api.straitly.ai/v1",
    default_env_key: "STRAITLY_API_KEY"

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

  @impl ReqLLM.Provider
  def build_body(request) do
    request
    |> Defaults.default_build_body()
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
  end
end

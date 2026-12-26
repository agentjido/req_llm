defmodule ReqLLM.Providers.BF16 do
  @moduledoc """
  bf16.ai provider using the OpenAI-compatible Chat Completions API.

  bf16.ai exposes uncensored open-weight models and smart-router aliases through
  `https://api.bf16.ai/v1`, so this provider reuses ReqLLM's OpenAI-compatible
  request, response, and streaming defaults. Concrete model IDs use the
  `vendor/model` form, for example `deepseek/deepseek-v4.1-flash-uncensored`,
  and smart-router aliases use `bf16/auto`, `bf16/auto:fast`,
  `bf16/auto:coding`, and `bf16/auto:reasoning`.
  `GET https://api.bf16.ai/v1/models` lists the live model catalog without a key,
  and `https://bf16.ai/pricing.json` publishes current per-model pricing.
  An ID that is not in LLMDB yet still works; ReqLLM logs an unverified-model warning.

  ## Configuration

      BF16_API_KEY=your-bf16-api-key

  Create a key at https://bf16.ai/dashboard/keys (docs: https://bf16.ai/docs).

  ## Examples

      ReqLLM.generate_text("bf16:deepseek/deepseek-v4.1-flash-uncensored", "Hello!",
        max_tokens: 256
      )

      ReqLLM.stream_text("bf16:bf16/auto", "Tell me a story", max_tokens: 512)
  """

  use ReqLLM.Provider,
    id: :bf16,
    default_base_url: "https://api.bf16.ai/v1",
    default_env_key: "BF16_API_KEY"

  alias ReqLLM.Provider.Defaults

  @provider_schema []
  @supported_operations [:chat, :object]

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts)
      when operation in @supported_operations do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    unsupported_operation(operation)
  end

  defp unsupported_operation(operation) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(@supported_operations)}"
     )}
  end
end

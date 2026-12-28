defmodule ReqLLM.Providers.Telnyx do
  @moduledoc """
  Telnyx provider using the OpenAI-compatible Chat Completions and Embeddings APIs.

  Telnyx Inference serves models at `https://api.telnyx.com/v2/ai/openai`, so this
  provider reuses ReqLLM's OpenAI-compatible request, response, streaming, and
  embedding defaults. Model IDs keep their `vendor/model` form, for example
  `zai-org/GLM-5.3-Flash`. `GET https://api.telnyx.com/v2/ai/openai/models` lists
  the models available to your account and needs an API key.
  An ID that is not in LLMDB yet still works; ReqLLM logs an unverified-model warning.

  ReqLLM's `%{type: "tool", name: name}` tool choice is sent in the Chat Completions
  `function` shape, because Telnyx returns HTTP 400 for the shorthand.

  ## Configuration

      TELNYX_API_KEY=your-telnyx-api-key

  Create a key in the Telnyx portal at https://portal.telnyx.com.

  ## Examples

      ReqLLM.generate_text("telnyx:zai-org/GLM-5.3-Flash", "Hello!", max_tokens: 1000)

      ReqLLM.stream_text("telnyx:zai-org/GLM-5.3-Flash", "Tell me a story", max_tokens: 2000)

      model =
        ReqLLM.model!(%{
          provider: :telnyx,
          id: "thenlper/gte-large",
          capabilities: %{embeddings: true}
        })

      ReqLLM.embed(model, "Hello!")
  """

  use ReqLLM.Provider,
    id: :telnyx,
    default_base_url: "https://api.telnyx.com/v2/ai/openai",
    default_env_key: "TELNYX_API_KEY"

  alias ReqLLM.Provider.Defaults

  @provider_schema []
  @supported_operations [:chat, :object, :embedding]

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
  def encode_body(request) do
    Defaults.encode_body_from_map(request, build_body(request))
  end

  @impl ReqLLM.Provider
  def build_body(request) do
    request
    |> Defaults.default_build_body()
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
  end
end

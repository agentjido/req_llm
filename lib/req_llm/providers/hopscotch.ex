defmodule ReqLLM.Providers.Hopscotch do
  @moduledoc """
  Hopscotch provider using the OpenAI-compatible Chat Completions and Embeddings APIs.

  Hopscotch is an OpenAI-compatible LLM router at `https://api.hopscotchlabs.ai/v1`, so this
  provider reuses ReqLLM's OpenAI-compatible request, response, streaming, and embedding
  defaults. Model IDs are pinned `provider/model` strings, for example `z-ai/glm-5.3`;
  a bare model name returns HTTP 400. `GET https://api.hopscotchlabs.ai/v1/models` lists the
  available models and needs an API key.

  For structured output, GLM-5.3 requires a tool call without naming the function.
  This provider uses `tool_choice: "required"` for that model when the catalog
  does not specify support for named functions.

  ## Configuration

      HOPSCOTCH_API_KEY=your-hopscotch-api-key

  Create a key at https://platform.hopscotchlabs.ai/keys.

  ## Examples

      ReqLLM.generate_text("hopscotch:z-ai/glm-5.3", "Hello!", max_tokens: 256)

      ReqLLM.stream_text("hopscotch:z-ai/glm-5.3", "Tell me a story", max_tokens: 512)

      model =
        ReqLLM.model!(%{
          provider: :hopscotch,
          id: "cohere/embed-english-v3.0",
          capabilities: %{embeddings: true}
        })

      ReqLLM.embed(model, "Hello!")
  """

  use ReqLLM.Provider,
    id: :hopscotch,
    default_base_url: "https://api.hopscotchlabs.ai/v1",
    default_env_key: "HOPSCOTCH_API_KEY"

  alias ReqLLM.Provider.Defaults

  @provider_schema []
  @supported_operations [:chat, :object, :embedding]

  @impl ReqLLM.Provider
  def prepare_request(:object, model_spec, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      Defaults.prepare_object_request(__MODULE__, object_model(model), input, opts)
    end
  end

  def prepare_request(operation, model_spec, input, opts)
      when operation in [:chat, :embedding] do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    unsupported_operation(operation)
  end

  # Older catalogs do not list Hopscotch or its restriction on named functions.
  defp object_model(%LLMDB.Model{id: "z-ai/glm-5.3"} = model) do
    capabilities = model.capabilities || %{}
    tools = Map.put_new(capabilities[:tools] || %{}, :forced_choice, false)
    %{model | capabilities: Map.put(capabilities, :tools, tools)}
  end

  defp object_model(model), do: model

  defp unsupported_operation(operation) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(@supported_operations)}"
     )}
  end
end

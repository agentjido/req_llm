defmodule ReqLLM.Providers.CheaperInference do
  @moduledoc """
  Cheaper Inference provider using the OpenAI-compatible Chat Completions API.

  Cheaper Inference exposes text models through `https://api.cheaperinference.com/v1`, so this
  provider reuses ReqLLM's OpenAI-compatible request, response, and streaming defaults.

  ## Configuration

      CHEAPERINFERENCE_API_KEY=your-api-key

  ## Examples

      ReqLLM.generate_text("cheaperinference:gpt-5.4-mini", "Hello!")

      ReqLLM.stream_text("cheaperinference:claude-sonnet-5", "Tell me a story",
        max_tokens: 512
      )
  """

  use ReqLLM.Provider,
    id: :cheaperinference,
    default_base_url: "https://api.cheaperinference.com/v1",
    default_env_key: "CHEAPERINFERENCE_API_KEY",
    supported_operations: [:chat, :object]

  @provider_schema []

  @doc false
  defdelegate prepare_planned_request(plan, prompt),
    to: ReqLLM.Provider.Defaults.RequestPreparation
end

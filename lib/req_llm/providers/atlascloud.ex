defmodule ReqLLM.Providers.AtlasCloud do
  @moduledoc """
  Atlas Cloud provider using the OpenAI-compatible Chat Completions API.

  Atlas Cloud exposes text models through `https://api.atlascloud.ai/v1`, so this
  provider reuses ReqLLM's OpenAI-compatible request, response, and streaming defaults.

  ## Configuration

      ATLASCLOUD_API_KEY=your-api-key

  ## Examples

      ReqLLM.generate_text("atlascloud:qwen/qwen3.5-flash", "Hello!")

      ReqLLM.stream_text("atlascloud:deepseek-ai/deepseek-v4-pro", "Tell me a story",
        max_tokens: 512
      )
  """

  use ReqLLM.Provider,
    id: :atlascloud,
    default_base_url: "https://api.atlascloud.ai/v1",
    default_env_key: "ATLASCLOUD_API_KEY",
    supported_operations: [:chat, :object]

  @provider_schema []

  @doc false
  defdelegate prepare_planned_request(plan, prompt),
    to: ReqLLM.Provider.Defaults.RequestPreparation
end

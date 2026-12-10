defmodule ReqLLM.Provider.ResolvedExecution do
  @moduledoc false

  @enforce_keys [:host, :provider_module, :api_module, :transport]
  defstruct @enforce_keys ++ [wire_protocol: nil, response_builder: nil, result_policy: nil]

  @typedoc """
  The body format a request uses, independent of the host that serves it.

    * `:openai_chat` - OpenAI Chat Completions (`messages`, `/chat/completions`).
    * `:openai_responses` - OpenAI Responses (`input`, `/responses`).
    * `:anthropic_messages` - Anthropic Messages (`messages`, `max_tokens`, content blocks).
    * `:google_gemini` - Google Gemini `generateContent` (`contents`, `generationConfig`).
    * `:google_interactions` - Google Interactions API (`/interactions`).
    * `:bedrock_converse` - Amazon Bedrock Converse (`/converse`, `/converse-stream`).
    * `:bedrock_meta_llama` - Amazon Bedrock InvokeModel Meta Llama prompt body (`prompt`, `max_gen_len`).
    * `:cohere_rerank` - Cohere rerank (`query`, `documents`, `top_n`).
    * `:provider` - Not classified; the provider module selects the format privately.
  """
  @type wire_protocol ::
          :openai_chat
          | :openai_responses
          | :anthropic_messages
          | :google_gemini
          | :google_interactions
          | :bedrock_converse
          | :bedrock_meta_llama
          | :cohere_rerank
          | :provider

  @type t :: %__MODULE__{
          host: atom(),
          provider_module: module(),
          wire_protocol: wire_protocol() | nil,
          api_module: module(),
          transport: ReqLLM.RequestPlan.transport(),
          response_builder: module() | nil,
          result_policy: ReqLLM.RequestPlan.result_policy() | nil
        }

  @wire_protocols [
    :openai_chat,
    :openai_responses,
    :anthropic_messages,
    :google_gemini,
    :google_interactions,
    :bedrock_converse,
    :bedrock_meta_llama,
    :cohere_rerank,
    :provider
  ]

  @doc false
  @spec wire_protocols() :: [wire_protocol()]
  def wire_protocols, do: @wire_protocols
end

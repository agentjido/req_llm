defmodule ReqLLM.Provider.ResponseBuilder do
  @moduledoc """
  Behaviour for provider-specific Response assembly from StreamChunks.

  Both streaming and non-streaming paths converge here, ensuring
  identical Response structs regardless of the code path taken.

  ## Why This Exists

  Different LLM providers have subtle differences in how they represent
  responses, tool calls, finish reasons, and metadata. Previously, these
  differences were handled in multiple places (streaming vs non-streaming,
  provider-specific decoders), leading to behavioral inconsistencies.

  This behaviour centralizes provider-specific Response assembly logic,
  ensuring that:

  1. Streaming and non-streaming produce identical Response structs
  2. Provider quirks are handled in one place per provider
  3. New providers have a clear extension point

  ## Provider-Specific Handling

  - **Anthropic**: Ensures content blocks are never empty (API requirement)
  - **OpenAI Responses API**: Propagates `response_id` for stateless multi-turn
  - **Google**: Detects `functionCall` to set correct finish_reason
  - **xAI**: Normalizes output watermark response metadata
  - **Default (OpenAI Chat)**: Standard handling for OpenAI-compatible providers

  ## Usage

  Both streaming and non-streaming paths should:

  1. Decode wire format to `[StreamChunk.t()]`
  2. Collect metadata (usage, finish_reason, provider-specific)
  3. Call the appropriate builder:

      builder = ResponseBuilder.for_model(model)
      {:ok, response} = builder.build_response(chunks, metadata, opts)

  """

  alias ReqLLM.Context
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk

  @type chunks :: [StreamChunk.t()]

  @type metadata :: %{
          optional(:usage) => map(),
          optional(:finish_reason) => atom(),
          optional(:response_id) => String.t(),
          optional(:provider_meta) => map()
        }

  @type opts :: [
          {:context, Context.t()},
          {:model, LLMDB.Model.t()}
        ]

  @doc """
  Build a Response struct from accumulated StreamChunks and metadata.

  This is the central point where provider-specific logic is applied to
  produce a consistent Response struct.

  ## Parameters

    * `chunks` - List of StreamChunk structs from stream processing or
      converted from non-streaming response
    * `metadata` - Map containing usage, finish_reason, and provider-specific
      metadata collected during response processing
    * `opts` - Keyword list with `:context` and `:model`

  ## Returns

    * `{:ok, Response.t()}` - Successfully built response
    * `{:error, term()}` - Build failed

  """
  @callback build_response(chunks(), metadata(), opts()) ::
              {:ok, Response.t()} | {:error, term()}

  @doc """
  Get the appropriate ResponseBuilder module for a given model.

  Routes to provider-specific builders based on model metadata:

    * Anthropic models → `Anthropic.ResponseBuilder`
    * Google/Gemini models → `Google.ResponseBuilder`
    * Vertex Claude models → `Anthropic.ResponseBuilder`
    * OpenAI Responses API models → `OpenAI.ResponsesAPI.ResponseBuilder`
    * xAI models → `XAI.ResponseBuilder`
    * All others → `Provider.Defaults.ResponseBuilder`

  ## Examples

      iex> model = ReqLLM.model!("anthropic:claude-3-haiku-20240307")
      iex> ResponseBuilder.for_model(model)
      ReqLLM.Providers.Anthropic.ResponseBuilder

      iex> model = ReqLLM.model!("openai:gpt-4o")
      iex> ResponseBuilder.for_model(model)
      ReqLLM.Provider.Defaults.ResponseBuilder

  """
  @spec for_model(LLMDB.Model.t()) :: module()
  def for_model(%LLMDB.Model{provider: provider} = model) do
    case Map.fetch(declaring_modules(), provider) do
      {:ok, provider_module} -> provider_module.resolved_response_builder(model)
      :error -> wire_builder(model)
    end
  end

  def for_model(_model), do: ReqLLM.Provider.Defaults.ResponseBuilder

  # A first-party provider module states its builder through the internal
  # `resolved_response_builder/1` declaration. The index maps each declaring
  # module's provider id to the module. It holds only ReqLLM's own modules, so
  # a custom provider registered under a first-party id does not change the
  # builder that id selects. Models of other providers use the wire rules.
  @declaring_modules_key {__MODULE__, :declaring_modules}

  defp declaring_modules do
    case :persistent_term.get(@declaring_modules_key, nil) do
      nil -> index_declaring_modules()
      modules -> modules
    end
  end

  defp index_declaring_modules do
    case :application.get_key(:req_llm, :modules) do
      {:ok, modules} ->
        index =
          for module <- modules,
              declares_response_builder?(module),
              into: %{},
              do: {module.provider_id(), module}

        :persistent_term.put(@declaring_modules_key, index)
        index

      :undefined ->
        %{}
    end
  end

  defp declares_response_builder?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :resolved_response_builder, 1) and
      function_exported?(module, :provider_id, 0)
  end

  defp wire_builder(%LLMDB.Model{extra: %{wire: %{protocol: "openai_responses"}}}),
    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder

  defp wire_builder(%LLMDB.Model{extra: %{wire: %{protocol: "openai_codex_responses"}}}),
    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder

  defp wire_builder(_model), do: ReqLLM.Provider.Defaults.ResponseBuilder
end

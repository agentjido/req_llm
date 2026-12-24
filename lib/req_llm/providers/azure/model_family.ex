defmodule ReqLLM.Providers.Azure.ModelFamily do
  @moduledoc false

  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  # Default formatters by model family prefix (used when model.extra.wire.protocol is not "openai_responses")
  @model_families %{
    "gpt" => Azure.OpenAI,
    "text-embedding" => Azure.OpenAI,
    "codex" => Azure.OpenAI,
    "o1" => Azure.OpenAI,
    "o3" => Azure.OpenAI,
    "o4" => Azure.OpenAI,
    "deepseek" => Azure.OpenAI,
    "mai-ds" => Azure.OpenAI,
    "claude" => Azure.Anthropic,
    "grok" => Azure.OpenAI,
    "Kimi" => Azure.OpenAI,
    "kimi" => Azure.OpenAI,
    "mistral" => Azure.OpenAI
  }

  @model_family_prefixes @model_families |> Map.keys() |> Enum.sort_by(&String.length/1, :desc)

  @spec ensure_responses_model(LLMDB.Model.t()) :: :ok | {:error, Exception.t()}
  def ensure_responses_model(%LLMDB.Model{} = model) do
    if uses_responses_api?(model) do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "model: compact_context requires an Azure OpenAI Responses API model (wire protocol openai_responses), got #{effective_model_id(model)}"
       )}
    end
  end

  @spec decode_formatter_stream_event(map(), LLMDB.Model.t(), String.t(), term()) ::
          {[ReqLLM.StreamChunk.t()], term()}
  def decode_formatter_stream_event(event, model, model_id, state) do
    formatter = get_formatter(model_id, model)

    cond do
      function_exported?(formatter, :decode_stream_event, 3) ->
        call_formatter(formatter, :decode_stream_event, [event, model, state])

      function_exported?(formatter, :decode_stream_event, 2) ->
        chunks = call_formatter(formatter, :decode_stream_event, [event, model])
        {chunks, state}

      true ->
        {[], state}
    end
  end

  @spec call_formatter(module(), atom(), [term()]) :: term()
  def call_formatter(formatter, function, args) do
    apply(formatter, function, args)
  end

  # Returns the model ID to use for API calls, preferring provider_model_id if set.
  @spec effective_model_id(LLMDB.Model.t()) :: String.t()
  def effective_model_id(model), do: model.provider_model_id || model.id

  # Checks if a model uses the Responses API.
  # Supports both nested `extra.wire.protocol` and flat `extra.wire_protocol`
  # metadata shapes used by llm_db.
  @spec uses_responses_api?(LLMDB.Model.t()) :: boolean()
  def uses_responses_api?(%LLMDB.Model{} = model) do
    wire_protocol(model) in ["openai_responses", "openai_codex_responses"]
  end

  defp wire_protocol(%LLMDB.Model{} = model) do
    get_in(model, [Access.key(:extra, %{}), :wire, :protocol]) ||
      get_in(model, [Access.key(:extra, %{}), "wire", "protocol"]) ||
      get_in(model, [Access.key(:extra, %{}), :wire_protocol]) ||
      get_in(model, [Access.key(:extra, %{}), "wire_protocol"])
  end

  # Determines the model family (claude, gpt-4o, o1, etc.) from a model ID.
  # Uses longest-prefix matching to handle overlapping prefixes correctly.
  @spec get_model_family(String.t()) :: String.t()
  def get_model_family(model_id) do
    case Enum.find(@model_family_prefixes, &String.starts_with?(model_id, &1)) do
      nil ->
        supported = @model_family_prefixes |> Enum.join(", ")

        raise ArgumentError, """
        Unknown Azure model family for '#{model_id}'.

        Supported model prefixes: #{supported}

        If this is a new model, add its prefix to @model_families in #{inspect(__MODULE__)}.
        """

      family ->
        family
    end
  end

  # Validates that a model supports embeddings (must be text-embedding-* family).
  @spec validate_embedding_model(String.t()) :: :ok | {:error, Exception.t()}
  def validate_embedding_model(model_id) do
    case get_model_family(model_id) do
      "text-embedding" ->
        :ok

      _ ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter: """
           Model '#{model_id}' does not support embeddings.

           For embeddings on Azure, use an OpenAI embedding model:
             azure:text-embedding-3-small
             azure:text-embedding-3-large
             azure:text-embedding-ada-002
           """
         )}
    end
  end

  # Validates that a model supports image generation (gpt-image-* models only).
  # Checked against the model id prefix rather than the coarse "gpt" family, so
  # chat models like gpt-4o are rejected here instead of failing server-side.
  @spec validate_image_model(term()) :: :ok | {:error, Exception.t()}
  def validate_image_model(model_id) do
    if is_binary(model_id) and String.starts_with?(model_id, "gpt-image") do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: """
         Model '#{model_id}' does not support image generation on Azure.

         Use a gpt-image model, e.g.:
           azure:gpt-image-1
           azure:gpt-image-1.5
           azure:gpt-image-2
         """
       )}
    end
  end

  # Returns the formatter module for a model.
  # Responses API models use Azure.ResponsesAPI adapter, others use family-specific formatters.
  @spec get_formatter(String.t(), LLMDB.Model.t()) :: module()
  def get_formatter(model_id, model) do
    if uses_responses_api?(model) do
      Azure.ResponsesAPI
    else
      model_family = get_model_family(model_id)
      Map.fetch!(@model_families, model_family)
    end
  end

  # Computes the default timeout based on model capabilities.
  # Reasoning/thinking models get longer timeouts (120-180s) than standard models (30s).
  @spec default_timeout_for_model(String.t(), keyword()) :: pos_integer()
  def default_timeout_for_model(model_id, opts) do
    model_family = get_model_family(model_id)

    has_thinking =
      Keyword.has_key?(opts, :thinking) ||
        get_in(opts, [:provider_options, :thinking]) ||
        get_in(opts, [:provider_options, :additional_model_request_fields, :thinking])

    reasoning_effort =
      opts[:reasoning_effort] || get_in(opts, [:provider_options, :reasoning_effort])

    cond do
      model_family == "claude" && (has_thinking || reasoning_effort) -> 180_000
      model_family in ["o1", "o3", "o4"] && reasoning_effort -> 180_000
      model_family in ["o1", "o3", "o4"] -> 120_000
      model_family in ["deepseek", "mai-ds"] -> 120_000
      AdapterHelpers.gpt5_model?(model_id) -> 120_000
      true -> 30_000
    end
  end
end

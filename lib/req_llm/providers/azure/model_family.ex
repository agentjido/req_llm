defmodule ReqLLM.Providers.Azure.ModelFamily do
  @moduledoc false

  alias ReqLLM.Providers.Azure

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

  @doc false

  def call_formatter(formatter, function, args) do
    apply(formatter, function, args)
  end

  # Retrieves an option with provider_options taking precedence over top-level opts.
  # This allows users to specify options either at the top level or nested under provider_options.
  @doc false
  def get_provider_option(opts, key, default) do
    provider_opts = Keyword.get(opts, :provider_options, [])

    case Keyword.fetch(provider_opts, key) do
      {:ok, value} -> value
      :error -> Keyword.get(opts, key, default)
    end
  end

  # Returns the model ID to use for API calls, preferring provider_model_id if set.
  @doc false
  def effective_model_id(model), do: model.provider_model_id || model.id

  # Checks if a model uses the Responses API.
  # Supports both nested `extra.wire.protocol` and flat `extra.wire_protocol`
  # metadata shapes used by llm_db.
  @doc false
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
  @doc false
  def get_model_family(model_id) do
    case model_family(model_id) do
      nil ->
        supported = @model_family_prefixes |> Enum.join(", ")

        raise ArgumentError, """
        Unknown Azure model family for '#{model_id}'.

        Supported model prefixes: #{supported}

        If this is a new model, add its prefix to @model_families in #{Azure}.
        """

      family ->
        family
    end
  end

  @doc false

  def model_family(model_id),
    do: Enum.find(@model_family_prefixes, &String.starts_with?(model_id, &1))

  # Validates that a model supports embeddings (must be text-embedding-* family).
  @doc false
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
  @doc false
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

  @doc false

  def formatter_wire_protocol(Azure.ResponsesAPI), do: :openai_responses
  def formatter_wire_protocol(Azure.OpenAI), do: :openai_chat
  def formatter_wire_protocol(Azure.Anthropic), do: :anthropic_messages

  # Returns the formatter module for a model.
  # Responses API models use Azure.ResponsesAPI adapter, others use family-specific formatters.
  @doc false
  def get_formatter(model_id, model) do
    if uses_responses_api?(model) do
      Azure.ResponsesAPI
    else
      model_family = get_model_family(model_id)
      Map.fetch!(@model_families, model_family)
    end
  end
end

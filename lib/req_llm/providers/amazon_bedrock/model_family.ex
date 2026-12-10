defmodule ReqLLM.Providers.AmazonBedrock.ModelFamily do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameter

  @dialyzer :no_match
  # Base URL will be constructed with region
  @model_families %{
    "anthropic" => ReqLLM.Providers.AmazonBedrock.Anthropic,
    "openai" => ReqLLM.Providers.AmazonBedrock.OpenAI,
    "meta" => ReqLLM.Providers.AmazonBedrock.Meta
  }

  @embedding_families %{
    "cohere" => ReqLLM.Providers.AmazonBedrock.Cohere
  }

  # Cross-region inference profile prefixes.
  # See: https://docs.aws.amazon.com/bedrock/latest/userguide/inference-profiles-support.html
  @region_prefixes ["us", "eu", "ap", "apac", "ca", "au", "jp", "us-gov", "global"]

  defp strip_region_prefix(model_id) do
    case String.split(model_id, ".", parts: 2) do
      [region, rest] when region in @region_prefixes -> rest
      _ -> model_id
    end
  end

  @doc false

  def openai_model_id(model_id) do
    model_id
    |> strip_region_prefix()
    |> String.replace_prefix("openai.", "")
  end

  @doc false

  def request_model_id(%LLMDB.Model{} = model), do: model.provider_model_id || model.id

  @doc false

  def get_model_family("arn:" <> _), do: nil

  def get_model_family(model_id) do
    model_family(model_id) ||
      raise ArgumentError, """
      Unsupported model family for: #{model_id}
      Currently supported: #{Map.keys(@model_families) |> Enum.join(", ")} (and others via Converse API)
      """
  end

  @doc false

  def model_family(model_id) do
    normalized_id = strip_region_prefix(model_id)

    found_family =
      @model_families
      |> Enum.find_value(fn {prefix, _module} ->
        if String.starts_with?(normalized_id, prefix <> "."), do: prefix
      end)

    # If no family found, extract prefix as family name (e.g., "mistral" from "mistral.model-id")
    # Models without a dedicated formatter will use Converse API
    family_from_prefix =
      case String.split(normalized_id, ".", parts: 2) do
        [prefix, _rest] when prefix != "" -> prefix
        _ -> nil
      end

    found_family || family_from_prefix
  end

  @doc false

  def get_embedding_formatter(model_id) do
    normalized_id = strip_region_prefix(model_id)

    result =
      @embedding_families
      |> Enum.find(fn {prefix, _module} ->
        String.starts_with?(normalized_id, prefix <> ".")
      end)

    case result do
      {family, formatter} ->
        {family, formatter}

      nil ->
        supported = Map.keys(@embedding_families) |> Enum.join(", ")

        raise InvalidParameter.exception(
                parameter:
                  "Embedding not supported for model: #{model_id}. " <>
                    "Supported embedding model families: #{supported}"
              )
    end
  end

  def normalize_model_id(model_id) when is_binary(model_id) do
    # Strip region prefixes from inference profile IDs for metadata lookup
    # (e.g., "us.anthropic.claude-3-sonnet" -> "anthropic.claude-3-sonnet")
    # (e.g., "au.anthropic.claude-sonnet-4-5" -> "anthropic.claude-sonnet-4-5")
    #
    # Note: This is ONLY for metadata lookup. The preserve_inference_profile? callback
    # controls whether the prefix is kept in API requests (see prepare_request/4).
    case String.split(model_id, ".", parts: 3) do
      [possible_region, _provider, _rest] when possible_region in @region_prefixes ->
        [_region, rest] = String.split(model_id, ".", parts: 2)
        rest

      _ ->
        model_id
    end
  end

  @doc false

  def get_formatter_module(model_family) do
    case Map.fetch(@model_families, model_family) do
      {:ok, module} ->
        module

      :error ->
        # Models without a dedicated formatter use Converse API
        ReqLLM.Providers.AmazonBedrock.Converse
    end
  end

  @doc false

  def with_family_formatter(opts, model_id),
    do: Keyword.put(opts, :formatter_module, get_formatter_module(get_model_family(model_id)))

  @doc false

  def call_formatter(formatter, function, args) do
    apply(formatter, function, args)
  end
end

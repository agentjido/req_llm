defmodule ReqLLM.Providers.Azure.Endpoints do
  @moduledoc false

  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.Azure.ModelFamily
  alias ReqLLM.Providers.Azure.RequestOptions

  @family_env_vars %{
    "claude" => "AZURE_ANTHROPIC_BASE_URL",
    "gpt" => "AZURE_OPENAI_BASE_URL",
    "text-embedding" => "AZURE_OPENAI_BASE_URL",
    "codex" => "AZURE_OPENAI_BASE_URL",
    "o1" => "AZURE_OPENAI_BASE_URL",
    "o3" => "AZURE_OPENAI_BASE_URL",
    "o4" => "AZURE_OPENAI_BASE_URL",
    "deepseek" => "AZURE_DEEPSEEK_BASE_URL",
    "mai-ds" => "AZURE_MAI_BASE_URL",
    "Kimi" => "AZURE_KIMI_BASE_URL",
    "kimi" => "AZURE_KIMI_BASE_URL",
    "mistral" => "AZURE_MISTRAL_BASE_URL"
  }

  @spec resolve_base_url(String.t(), keyword()) :: String.t()
  def resolve_base_url(model_family, opts) do
    # Standard precedence: opts -> app config -> env var -> default
    opts[:base_url] ||
      Application.get_env(:req_llm, :azure, []) |> Keyword.get(:base_url) ||
      env_base_url(model_family) ||
      System.get_env("AZURE_BASE_URL") ||
      Azure.default_base_url()
  end

  defp env_base_url(model_family) do
    case Map.get(@family_env_vars, model_family) do
      nil -> nil
      env_var -> System.get_env(env_var)
    end
  end

  @spec build_auth_header(String.t(), String.t(), String.t() | nil) :: {String.t(), String.t()}
  def build_auth_header("Bearer " <> token, _model_family, _base_url) do
    token = String.trim(token)

    cond do
      token == "" ->
        raise ReqLLM.Error.Invalid.Parameter.exception(
                parameter: ":api_key - Bearer token cannot be empty"
              )

      String.contains?(token, ["\r", "\n"]) ->
        raise ReqLLM.Error.Invalid.Parameter.exception(
                parameter: ":api_key - Bearer token contains invalid characters"
              )

      true ->
        {"authorization", "Bearer #{token}"}
    end
  end

  def build_auth_header(api_key, "microsoft-decision", _base_url), do: {"api-key", api_key}

  def build_auth_header(api_key, "claude", _base_url) do
    {"x-api-key", api_key}
  end

  def build_auth_header(api_key, _model_family, base_url) do
    if Azure.uses_foundry_format?(base_url) do
      {"authorization", "Bearer #{api_key}"}
    else
      {"api-key", api_key}
    end
  end

  @spec validate_base_url!(String.t() | nil) :: :ok
  def validate_base_url!(base_url) when base_url in [nil, ""] do
    raise ArgumentError, """
    Azure requires a base_url for your resource.

    Please provide one of:
      # Azure OpenAI Service (traditional)
      base_url: "https://YOUR-RESOURCE-NAME.openai.azure.com/openai"

      # Azure AI Foundry
      base_url: "https://YOUR-RESOURCE-NAME.services.ai.azure.com"

    Or set the AZURE_OPENAI_BASE_URL environment variable.
    """
  end

  def validate_base_url!(_base_url), do: :ok

  # Builds the endpoint path based on model type, family, and endpoint format.
  # Supports three Azure endpoint formats:
  # - Traditional (cognitiveservices.azure.com): /deployments/{deployment}/chat/completions
  # - Foundry (services.ai.azure.com): /models/chat/completions (model in body)
  # - v1 GA (/openai/v1 path): /chat/completions or /responses (no api-version, model in body)
  # Special cases:
  # - Responses API models: /responses (model in body)
  # - Claude: /v1/messages (model in body)
  @spec get_chat_endpoint_path(
          String.t(),
          LLMDB.Model.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) :: String.t()
  def get_chat_endpoint_path(model_id, model, deployment, api_version, base_url)
      when is_struct(model) do
    cond do
      Azure.uses_v1_ga_format?(base_url) and ModelFamily.uses_responses_api?(model) ->
        "/responses"

      ModelFamily.uses_responses_api?(model) ->
        "/responses?api-version=#{api_version}"

      true ->
        get_chat_endpoint_path_by_family(model_id, deployment, api_version, base_url)
    end
  end

  @spec get_compact_endpoint_path(String.t(), String.t() | nil) :: String.t()
  def get_compact_endpoint_path(api_version, base_url) do
    if Azure.uses_v1_ga_format?(base_url) do
      "/responses/compact"
    else
      "/responses/compact?api-version=#{api_version}"
    end
  end

  defp get_chat_endpoint_path_by_family(model_id, deployment, api_version, base_url) do
    model_family = ModelFamily.get_model_family(model_id)

    case model_family do
      "claude" ->
        # Azure Anthropic: model goes in body, not URL
        "/v1/messages"

      _ ->
        cond do
          Azure.uses_v1_ga_format?(base_url) ->
            # Azure OpenAI v1 GA: no api-version, model in body
            "/chat/completions"

          Azure.uses_foundry_format?(base_url) ->
            # Azure AI Foundry: model specified in request body
            "/models/chat/completions?api-version=#{api_version}"

          true ->
            # Azure OpenAI (traditional): deployment in URL determines model
            "/deployments/#{deployment}/chat/completions?api-version=#{api_version}"
        end
    end
  end

  # Builds the embedding endpoint path based on endpoint format.
  @spec get_embedding_endpoint_path(String.t(), String.t(), String.t() | nil) :: String.t()
  def get_embedding_endpoint_path(deployment, api_version, base_url) do
    cond do
      Azure.uses_v1_ga_format?(base_url) ->
        # Azure OpenAI v1 GA: no api-version, model in body
        "/embeddings"

      Azure.uses_foundry_format?(base_url) ->
        # Azure AI Foundry: model specified in request body
        "/models/embeddings?api-version=#{api_version}"

      true ->
        # Azure OpenAI (traditional): deployment in URL determines model
        "/deployments/#{deployment}/embeddings?api-version=#{api_version}"
    end
  end

  # Builds the image endpoint path (kind is :generation | :edit).
  # Foundry endpoints have no documented image generation path, so they are
  # rejected with a clear error instead of guessing a URL.
  @spec get_image_endpoint_path(:generation | :edit, String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, Exception.t()}
  def get_image_endpoint_path(kind, deployment, api_version, base_url) do
    path = ReqLLM.Images.OpenAICompatible.path(kind)

    cond do
      Azure.uses_v1_ga_format?(base_url) ->
        {:ok, path}

      Azure.uses_foundry_format?(base_url) ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "base_url: image generation is not supported on Azure AI Foundry " <>
               "(.services.ai.azure.com) endpoints. Use an Azure OpenAI resource " <>
               "(https://YOUR-RESOURCE.openai.azure.com/openai or .../openai/v1)."
         )}

      true ->
        {:ok, "/deployments/#{deployment}#{path}?api-version=#{api_version}"}
    end
  end

  # Returns Anthropic-specific headers for Claude models on Azure.
  @spec get_anthropic_headers(String.t(), keyword()) :: [{String.t(), String.t()}]
  def get_anthropic_headers(model_id, opts) do
    model_family = ModelFamily.get_model_family(model_id)

    case model_family do
      "claude" ->
        version =
          RequestOptions.get_provider_option(
            opts,
            :anthropic_version,
            default_anthropic_version()
          )

        [{"anthropic-version", version}]

      _ ->
        []
    end
  end

  defp default_anthropic_version do
    Azure.provider_schema().schema[:anthropic_version][:default]
  end

  # Adds the model field to request body when the URL doesn't carry the
  # deployment. Required for Foundry (/models/...) and v1 GA (/openai/v1/...).
  # Traditional Azure OpenAI format puts the deployment in the URL path so
  # the body must NOT include a model field.
  @spec maybe_add_model_for_foundry(map(), String.t() | nil, String.t() | nil) :: map()
  def maybe_add_model_for_foundry(body, deployment, base_url)
      when is_map(body) and is_binary(deployment) and deployment != "" do
    if Azure.uses_foundry_format?(base_url) or Azure.uses_v1_ga_format?(base_url) do
      Map.put(body, "model", deployment)
    else
      body
    end
  end

  def maybe_add_model_for_foundry(body, _deployment, _base_url), do: body

  # Joins a base URL and a path without producing a double-slash when the
  # caller passes a trailing-slash base URL (e.g. ".../openai/v1/").
  # Path is always expected to start with "/"; we strip duplicate leading
  # slashes after the base URL has been trimmed.
  @spec join_url(String.t(), String.t()) :: String.t()
  def join_url(base_url, path) when is_binary(base_url) and is_binary(path) do
    String.trim_trailing(base_url, "/") <> path
  end
end

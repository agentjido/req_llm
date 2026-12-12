defmodule ReqLLM.Providers.Azure.Endpoints do
  @moduledoc false

  import ReqLLM.Providers.Azure, only: [default_base_url: 0]

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [get_model_family: 1, get_provider_option: 3, uses_responses_api?: 1]

  require Logger

  @default_api_version "2025-04-01-preview"
  @default_foundry_api_version "2024-05-01-preview"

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

  @doc false

  def extract_azure_credentials(model, opts) do
    # base_url should already be resolved and set in opts by prepare_request
    base_url = opts[:base_url] || raise "base_url not set - this is a bug"
    validate_base_url!(base_url)

    default_version =
      if uses_foundry_format?(base_url),
        do: @default_foundry_api_version,
        else: @default_api_version

    api_version = get_provider_option(opts, :api_version, default_version)
    deployment = get_deployment_with_warning(model, opts)

    {api_version, deployment, base_url}
  end

  @doc false

  def resolve_base_url(model_family, opts) do
    # Standard precedence: opts -> app config -> env var -> default
    opts[:base_url] ||
      Application.get_env(:req_llm, :azure, []) |> Keyword.get(:base_url) ||
      env_base_url(model_family) ||
      System.get_env("AZURE_BASE_URL") ||
      default_base_url()
  end

  defp env_base_url(model_family) do
    case Map.get(@family_env_vars, model_family) do
      nil -> nil
      env_var -> System.get_env(env_var)
    end
  end

  defp get_deployment_with_warning(model, opts) do
    explicit_deployment =
      get_in(opts, [:provider_options, :deployment]) || Keyword.get(opts, :deployment)

    if explicit_deployment do
      explicit_deployment
    else
      Logger.warning(
        "No deployment specified for Azure model '#{model.id}'. " <>
          "Defaulting to '#{model.id}' as deployment name. " <>
          "Set deployment: \"your-deployment-name\" to avoid this warning."
      )

      model.id
    end
  end

  @doc false

  def get_evaluation_deployment_with_warning(model, opts) do
    case get_in(opts, [:provider_options, :deployment]) do
      deployment when is_binary(deployment) ->
        deployment

      _ ->
        Logger.warning(
          "No deployment specified for Azure evaluation model '#{model.id}'. " <>
            "Defaulting to '#{model.id}' as deployment name. " <>
            "Set provider_options: [azure: [deployment: \"your-deployment-name\"]] " <>
            "to avoid this warning."
        )

        model.id
    end
  end

  @doc false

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
  @doc false
  def get_chat_endpoint_path(model_id, model, deployment, api_version, base_url)
      when is_struct(model) do
    cond do
      uses_v1_ga_format?(base_url) and uses_responses_api?(model) ->
        "/responses"

      uses_responses_api?(model) ->
        "/responses?api-version=#{api_version}"

      true ->
        get_chat_endpoint_path_by_family(model_id, deployment, api_version, base_url)
    end
  end

  @doc false

  def get_compact_endpoint_path(api_version, base_url) do
    if uses_v1_ga_format?(base_url) do
      "/responses/compact"
    else
      "/responses/compact?api-version=#{api_version}"
    end
  end

  defp get_chat_endpoint_path_by_family(model_id, deployment, api_version, base_url) do
    model_family = get_model_family(model_id)

    case model_family do
      "claude" ->
        # Azure Anthropic: model goes in body, not URL
        "/v1/messages"

      _ ->
        cond do
          uses_v1_ga_format?(base_url) ->
            # Azure OpenAI v1 GA: no api-version, model in body
            "/chat/completions"

          uses_foundry_format?(base_url) ->
            # Azure AI Foundry: model specified in request body
            "/models/chat/completions?api-version=#{api_version}"

          true ->
            # Azure OpenAI (traditional): deployment in URL determines model
            "/deployments/#{deployment}/chat/completions?api-version=#{api_version}"
        end
    end
  end

  # Builds the embedding endpoint path based on endpoint format.
  @doc false
  def get_embedding_endpoint_path(deployment, api_version, base_url) do
    cond do
      uses_v1_ga_format?(base_url) ->
        # Azure OpenAI v1 GA: no api-version, model in body
        "/embeddings"

      uses_foundry_format?(base_url) ->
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
  @doc false
  def get_image_endpoint_path(kind, deployment, api_version, base_url) do
    path = ReqLLM.Images.OpenAICompatible.path(kind)

    cond do
      uses_v1_ga_format?(base_url) ->
        {:ok, path}

      uses_foundry_format?(base_url) ->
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

  # Detects if the base_url uses Azure AI Foundry format based on domain.
  # Foundry format uses /models/chat/completions with model in request body.
  # Traditional format uses /deployments/{deployment}/chat/completions.
  @doc false
  def uses_foundry_format?(base_url) when is_binary(base_url) do
    case URI.parse(base_url) do
      %URI{host: nil} -> false
      %URI{host: host} -> String.ends_with?(host, ".services.ai.azure.com")
    end
  end

  def uses_foundry_format?(_), do: false

  # Detects if the base_url targets the Azure OpenAI v1 GA API.
  # v1 GA URLs have `/openai/v1` in the path. They drop the `api-version`
  # query parameter and require `model` in the request body (deployment name).
  # See https://learn.microsoft.com/azure/ai-services/openai/api-version-lifecycle
  @doc false
  def uses_v1_ga_format?(base_url) when is_binary(base_url) do
    case URI.parse(base_url) do
      %URI{path: nil} ->
        false

      %URI{path: path} ->
        String.contains?(path, "/openai/v1")
    end
  end

  def uses_v1_ga_format?(_), do: false

  # Adds the model field to request body when the URL doesn't carry the
  # deployment. Required for Foundry (/models/...) and v1 GA (/openai/v1/...).
  # Traditional Azure OpenAI format puts the deployment in the URL path so
  # the body must NOT include a model field.
  @doc false
  def maybe_add_model_for_foundry(body, deployment, base_url)
      when is_map(body) and is_binary(deployment) and deployment != "" do
    if uses_foundry_format?(base_url) or uses_v1_ga_format?(base_url) do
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
  @doc false
  def join_url(base_url, path) when is_binary(base_url) and is_binary(path) do
    String.trim_trailing(base_url, "/") <> path
  end
end

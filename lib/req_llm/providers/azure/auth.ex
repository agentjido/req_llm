defmodule ReqLLM.Providers.Azure.Auth do
  @moduledoc false

  import ReqLLM.Providers.Azure, only: [supported_provider_options: 0]
  import ReqLLM.Providers.Azure.Endpoints, only: [uses_foundry_format?: 1]
  import ReqLLM.Providers.Azure.ModelFamily, only: [get_model_family: 1, get_provider_option: 3]

  alias ReqLLM.HTTP.Request

  require Logger

  @anthropic_version "2023-06-01"

  @family_api_key_env_vars %{
    "claude" => "AZURE_ANTHROPIC_API_KEY",
    "gpt" => "AZURE_OPENAI_API_KEY",
    "text-embedding" => "AZURE_OPENAI_API_KEY",
    "codex" => "AZURE_OPENAI_API_KEY",
    "o1" => "AZURE_OPENAI_API_KEY",
    "o3" => "AZURE_OPENAI_API_KEY",
    "o4" => "AZURE_OPENAI_API_KEY",
    "deepseek" => "AZURE_DEEPSEEK_API_KEY",
    "mai-ds" => "AZURE_MAI_API_KEY",
    "Kimi" => "AZURE_KIMI_API_KEY",
    "kimi" => "AZURE_KIMI_API_KEY",
    "mistral" => "AZURE_MISTRAL_API_KEY"
  }

  @doc false

  def resolve_api_key(model_family, _model, opts) do
    {api_key, source} =
      cond do
        key = opts[:api_key] ->
          {key, "opts[:api_key]"}

        key = Application.get_env(:req_llm, :azure_api_key) ->
          {key, "app config"}

        key = env_api_key(model_family) ->
          {key, "#{Map.get(@family_api_key_env_vars, model_family)}"}

        key = System.get_env("AZURE_API_KEY") ->
          {key, "AZURE_API_KEY"}

        true ->
          {nil, "none"}
      end

    auth_mode =
      if api_key && String.starts_with?(api_key, "Bearer "), do: "bearer", else: "api_key"

    Logger.debug(
      "[Azure resolve_api_key] model_family=#{model_family}, source=#{source}, " <>
        "auth_mode=#{auth_mode}, key_present=#{not is_nil(api_key)}"
    )

    if is_nil(api_key) or api_key == "" do
      family_env = Map.get(@family_api_key_env_vars, model_family, "AZURE_API_KEY")

      raise ReqLLM.Error.Invalid.Parameter.exception(
              parameter:
                ":api_key option, config :req_llm, :azure_api_key, " <>
                  "#{family_env}, or AZURE_API_KEY env var"
            )
    end

    extra_option_keys =
      [
        :model,
        :compiled_schema,
        :temperature,
        :max_tokens,
        :max_completion_tokens,
        :app_referer,
        :app_title,
        :fixture,
        :api_key,
        :on_unsupported,
        :n,
        :tools,
        :tool_choice,
        :tool_call_id_compat,
        :http_options,
        :telemetry,
        :telemetry_original_opts,
        :frequency_penalty,
        :system_prompt,
        :top_p,
        :presence_penalty,
        :seed,
        :stop,
        :user,
        :reasoning_effort,
        :reasoning_token_budget
      ] ++ supported_provider_options()

    {api_key, extra_option_keys}
  end

  defp env_api_key(model_family) do
    case Map.get(@family_api_key_env_vars, model_family) do
      nil -> nil
      env_var -> System.get_env(env_var)
    end
  end

  @doc false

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
    if uses_foundry_format?(base_url) do
      {"authorization", "Bearer #{api_key}"}
    else
      {"api-key", api_key}
    end
  end

  @doc false
  @spec put_auth_header(Request.t(), String.t(), String.t(), String.t()) :: Request.t()
  def put_auth_header(%Request{} = request, api_key, model_family, base_url) do
    {header_name, header_value} = build_auth_header(api_key, model_family, base_url)
    Request.put_header(request, header_name, header_value)
  end

  @doc false
  @spec put_anthropic_headers(Request.t(), String.t(), keyword() | map()) :: Request.t()
  def put_anthropic_headers(%Request{} = request, model_id, opts) do
    Request.put_headers(request, get_anthropic_headers(model_id, opts))
  end

  @doc false
  @spec get_anthropic_headers(String.t(), keyword() | map()) :: [{String.t(), String.t()}]
  def get_anthropic_headers(model_id, opts) do
    model_family = get_model_family(model_id)

    case model_family do
      "claude" ->
        version = get_provider_option(opts, :anthropic_version, @anthropic_version)
        [{"anthropic-version", version}]

      _ ->
        []
    end
  end
end

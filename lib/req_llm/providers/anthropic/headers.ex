defmodule ReqLLM.Providers.Anthropic.Headers do
  @moduledoc false

  import ReqLLM.Providers.Anthropic.PromptCaching, only: [has_prompt_caching?: 1]
  import ReqLLM.Providers.Anthropic.Shared, only: [get_option: 2, get_option: 3]

  import ReqLLM.Providers.Anthropic.Subscription,
    only: [subscription_beta_features: 2, subscription_header_list: 2]

  alias ReqLLM.HTTP.Request

  @default_anthropic_version "2023-06-01"
  @anthropic_beta_tools "tools-2024-05-16"
  @anthropic_beta_prompt_caching "prompt-caching-2024-07-31"
  @anthropic_beta_files_api "files-api-2025-04-14"

  @doc false
  def build_request_headers(opts, credential) do
    [
      {"content-type", "application/json"}
      | auth_header_list(credential)
    ] ++
      subscription_header_list(credential, opts) ++
      [{"anthropic-version", get_anthropic_version(opts)}]
  end

  @doc false
  @spec put_auth_headers(Request.t(), map()) :: Request.t()
  def put_auth_headers(%Request{} = request, credential) do
    Request.put_headers(request, auth_header_list(credential))
  end

  defp auth_header_list(%{kind: :oauth_access_token, token: token}) do
    [{"authorization", "Bearer #{token}"}]
  end

  defp auth_header_list(%{kind: :api_key, token: token, auth_scheme: :bearer}) do
    [{"authorization", "Bearer #{token}"}]
  end

  defp auth_header_list(%{kind: :api_key, token: token}) do
    [{"x-api-key", token}]
  end

  @doc false
  def resolve_credential(model, opts) do
    scheme =
      get_option(opts, :auth_scheme) ||
        get_option(get_option(opts, :provider_options, []), :auth_scheme) ||
        Application.get_env(:req_llm, :anthropic_auth_scheme, :x_api_key)

    if scheme not in [:x_api_key, :bearer] do
      raise ReqLLM.Error.Invalid.Parameter,
        parameter: "Anthropic auth_scheme must be :x_api_key or :bearer"
    end

    model |> ReqLLM.Auth.resolve!(opts) |> Map.put(:auth_scheme, scheme)
  end

  @doc false
  def build_beta_headers(opts, credential) do
    case beta_features(opts, credential) do
      [] ->
        []

      features ->
        beta_header =
          features
          |> Enum.uniq()
          |> Enum.join(",")

        [{"anthropic-beta", beta_header}]
    end
  end

  @doc false
  def get_anthropic_version(user_opts) do
    Keyword.get(user_opts, :anthropic_version, @default_anthropic_version)
  end

  @doc false
  @spec put_beta_header(Request.t(), keyword(), map()) :: Request.t()
  def put_beta_header(%Request{} = request, user_opts, credential) do
    case beta_features(user_opts, credential) do
      [] ->
        request

      features ->
        beta_header =
          features
          |> Enum.uniq()
          |> Enum.join(",")

        Request.put_header(request, "anthropic-beta", beta_header)
    end
  end

  defp beta_features(opts, credential) do
    beta_features = manual_beta_features(opts) ++ subscription_beta_features(credential, opts)

    beta_features =
      if has_tools?(opts) do
        [@anthropic_beta_tools | beta_features]
      else
        beta_features
      end

    beta_features =
      if has_legacy_thinking?(opts) do
        ["interleaved-thinking-2025-05-14" | beta_features]
      else
        beta_features
      end

    beta_features =
      if has_prompt_caching?(opts) do
        [@anthropic_beta_prompt_caching | beta_features]
      else
        beta_features
      end

    beta_features =
      if has_files_api_reference?(opts) do
        [@anthropic_beta_files_api | beta_features]
      else
        beta_features
      end

    Enum.uniq(beta_features)
  end

  defp manual_beta_features(opts) do
    provider_opts = get_option(opts, :provider_options, [])

    [get_option(opts, :anthropic_beta), get_option(provider_opts, :anthropic_beta)]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.reject(&is_nil/1)
  end

  defp has_tools?(user_opts) do
    provider_opts = Keyword.get(user_opts, :provider_options, [])
    tools = Keyword.get(user_opts, :tools, [])

    server_tools? =
      Enum.any?([:web_search, :web_fetch], fn key ->
        is_map(get_option(user_opts, key) || get_option(provider_opts, key))
      end)

    (is_list(tools) and tools != []) or server_tools?
  end

  defp has_thinking?(user_opts) do
    thinking = Keyword.get(user_opts, :thinking)
    reasoning_effort = Keyword.get(user_opts, :reasoning_effort)
    provider_options = Keyword.get(user_opts, :provider_options, [])
    provider_reasoning_effort = Keyword.get(provider_options, :reasoning_effort)

    not is_nil(thinking) or not is_nil(reasoning_effort) or not is_nil(provider_reasoning_effort)
  end

  defp has_legacy_thinking?(user_opts) do
    provider_options = Keyword.get(user_opts, :provider_options, [])

    case Keyword.get(user_opts, :thinking) || get_option(provider_options, :thinking) do
      %{type: "adaptive"} -> false
      %{"type" => "adaptive"} -> false
      nil -> has_thinking?(user_opts)
      _ -> true
    end
  end

  defp has_files_api_reference?(opts) do
    opts
    |> get_option(:context)
    |> context_has_files_api_reference?()
  end

  defp context_has_files_api_reference?(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)
    Enum.any?(messages, &message_has_files_api_reference?/1)
  end

  defp context_has_files_api_reference?(_context), do: false

  defp message_has_files_api_reference?(%ReqLLM.Message{content: content}) do
    content
    |> List.wrap()
    |> Enum.any?(&content_part_has_file_id?/1)
  end

  defp message_has_files_api_reference?(_message), do: false

  defp content_part_has_file_id?(%ReqLLM.Message.ContentPart{file_id: file_id}) do
    is_binary(file_id) and file_id != ""
  end

  defp content_part_has_file_id?(part) when is_map(part) do
    source = Map.get(part, :source) || Map.get(part, "source")

    file_id =
      Map.get(part, :file_id) ||
        Map.get(part, "file_id") ||
        if(is_map(source), do: Map.get(source, :file_id) || Map.get(source, "file_id"))

    is_binary(file_id) and file_id != ""
  end

  defp content_part_has_file_id?(_part), do: false
end

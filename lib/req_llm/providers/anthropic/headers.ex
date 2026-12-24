defmodule ReqLLM.Providers.Anthropic.Headers do
  @moduledoc false

  alias ReqLLM.Providers.Anthropic

  @default_anthropic_version "2023-06-01"
  @anthropic_beta_tools "tools-2024-05-16"
  @anthropic_beta_prompt_caching "prompt-caching-2024-07-31"
  @anthropic_beta_files_api "files-api-2025-04-14"
  @claude_subscription_betas ["oauth-2025-04-20", "interleaved-thinking-2025-05-14"]
  @claude_subscription_x_app "claude-code"
  @claude_subscription_code_version "2.1.322"

  @type credential :: %{
          required(:kind) => ReqLLM.Auth.credential_kind(),
          required(:token) => String.t(),
          optional(atom()) => term()
        }

  @spec build_request_headers(keyword(), credential()) :: [{String.t(), String.t()}]
  def build_request_headers(opts, credential) do
    [
      {"content-type", "application/json"}
      | auth_header_list(credential)
    ] ++
      subscription_header_list(credential, opts) ++
      [{"anthropic-version", get_anthropic_version(opts)}]
  end

  @spec put_auth_headers(Req.Request.t(), credential()) :: Req.Request.t()
  def put_auth_headers(request, credential) do
    Enum.reduce(auth_header_list(credential), request, fn {name, value}, req ->
      Req.Request.put_header(req, name, value)
    end)
  end

  @spec put_subscription_headers(Req.Request.t(), credential(), keyword() | map()) ::
          Req.Request.t()
  def put_subscription_headers(request, credential, opts) do
    Enum.reduce(subscription_header_list(credential, opts), request, fn {name, value}, req ->
      Req.Request.put_header(req, name, value)
    end)
  end

  @spec put_subscription_beta_param(Req.Request.t(), credential(), keyword() | map()) ::
          Req.Request.t()
  def put_subscription_beta_param(request, credential, opts) do
    if claude_subscription?(credential, opts) do
      params = put_request_param(request.options[:params], :beta, "true")
      Req.Request.merge_options(request, params: params)
    else
      request
    end
  end

  defp put_request_param(nil, key, value), do: [{key, value}]

  defp put_request_param(params, key, value) when is_list(params) do
    Keyword.put(params, key, value)
  end

  defp put_request_param(params, key, value) when is_map(params) do
    Map.put(params, key, value)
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

  @spec resolve_credential(LLMDB.Model.t(), keyword()) :: credential()
  def resolve_credential(model, opts) do
    scheme =
      Anthropic.get_option(opts, :auth_scheme) ||
        Anthropic.get_option(Anthropic.get_option(opts, :provider_options, []), :auth_scheme) ||
        Application.get_env(:req_llm, :anthropic_auth_scheme, :x_api_key)

    if scheme not in [:x_api_key, :bearer] do
      raise ReqLLM.Error.Invalid.Parameter,
        parameter: "Anthropic auth_scheme must be :x_api_key or :bearer"
    end

    model |> ReqLLM.Auth.resolve!(opts) |> Map.put(:auth_scheme, scheme)
  end

  defp subscription_header_list(credential, opts) do
    if claude_subscription?(credential, opts) do
      version = claude_subscription_code_version(opts)

      [
        {"user-agent", "claude-cli/#{version} (external, cli)"},
        {"x-app", @claude_subscription_x_app}
      ]
    else
      []
    end
  end

  @spec add_subscription_beta_query(String.t(), {credential(), keyword() | map()}) :: String.t()
  def add_subscription_beta_query(url, {credential, opts}) do
    if claude_subscription?(credential, opts) do
      uri = URI.parse(url)
      query = uri.query || ""
      params = URI.decode_query(query) |> Map.put("beta", "true")
      %{uri | query: URI.encode_query(params)} |> URI.to_string()
    else
      url
    end
  end

  @spec build_beta_headers(keyword(), credential()) :: [{String.t(), String.t()}]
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

  defp subscription_beta_features(credential, opts) do
    if claude_subscription?(credential, opts) do
      @claude_subscription_betas
    else
      []
    end
  end

  @spec get_anthropic_version(keyword()) :: String.t()
  def get_anthropic_version(user_opts) do
    Keyword.get(user_opts, :anthropic_version, @default_anthropic_version)
  end

  @spec claude_subscription?(term(), keyword() | map()) :: boolean()
  def claude_subscription?(%{kind: :oauth_access_token}, opts) do
    provider_opts = Anthropic.get_option(opts, :provider_options, []) || []

    Anthropic.get_option(opts, :with_claude_subscription) == true or
      Anthropic.get_option(provider_opts, :with_claude_subscription) == true
  end

  def claude_subscription?(_credential, _opts), do: false

  @spec claude_subscription_code_version(keyword() | map()) :: String.t()
  def claude_subscription_code_version(opts) do
    provider_opts = Anthropic.get_option(opts, :provider_options, []) || []

    Anthropic.get_option(opts, :claude_code_version) ||
      Anthropic.get_option(provider_opts, :claude_code_version) ||
      @claude_subscription_code_version
  end

  @spec put_beta_header(Req.Request.t(), keyword(), credential()) :: Req.Request.t()
  def put_beta_header(request, user_opts, credential) do
    case beta_features(user_opts, credential) do
      [] ->
        request

      features ->
        beta_header =
          features
          |> Enum.uniq()
          |> Enum.join(",")

        Req.Request.put_header(request, "anthropic-beta", beta_header)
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
      if Anthropic.has_prompt_caching?(opts) do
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
    provider_opts = Anthropic.get_option(opts, :provider_options, [])

    [
      Anthropic.get_option(opts, :anthropic_beta),
      Anthropic.get_option(provider_opts, :anthropic_beta)
    ]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.reject(&is_nil/1)
  end

  defp has_tools?(user_opts) do
    provider_opts = Keyword.get(user_opts, :provider_options, [])
    tools = Keyword.get(user_opts, :tools, [])

    server_tools? =
      Enum.any?([:web_search, :web_fetch], fn key ->
        is_map(Anthropic.get_option(user_opts, key) || Anthropic.get_option(provider_opts, key))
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

    case Keyword.get(user_opts, :thinking) || Anthropic.get_option(provider_options, :thinking) do
      %{type: "adaptive"} -> false
      %{"type" => "adaptive"} -> false
      nil -> has_thinking?(user_opts)
      _ -> true
    end
  end

  defp has_files_api_reference?(opts) do
    opts
    |> Anthropic.get_option(:context)
    |> context_has_files_api_reference?()
  end

  defp context_has_files_api_reference?(%ReqLLM.Context{messages: messages}) do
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

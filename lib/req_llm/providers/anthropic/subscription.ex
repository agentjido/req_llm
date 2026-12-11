defmodule ReqLLM.Providers.Anthropic.Subscription do
  @moduledoc false

  import ReqLLM.Providers.Anthropic.Shared, only: [get_option: 2, get_option: 3]

  alias ReqLLM.HTTP.Request

  @claude_subscription_betas ["oauth-2025-04-20", "interleaved-thinking-2025-05-14"]
  @claude_subscription_x_app "claude-code"
  @claude_subscription_identity "You are a Claude agent, built on Anthropic's Claude Agent SDK."
  @claude_subscription_billing_salt "59cf53e54c78"
  @claude_subscription_billing_positions [4, 7, 20]
  @claude_subscription_code_version "2.1.322"
  @claude_subscription_entrypoint "sdk-cli"

  @doc false
  @spec put_subscription_headers(Request.t(), term(), keyword() | map()) :: Request.t()
  def put_subscription_headers(%Request{} = request, credential, opts) do
    Request.put_headers(request, subscription_header_list(credential, opts))
  end

  @doc false
  @spec put_subscription_beta_param(Request.t(), term(), keyword() | map()) :: Request.t()
  def put_subscription_beta_param(%Request{} = request, credential, opts) do
    if claude_subscription?(credential, opts) do
      params = put_request_param(request.params, :beta, "true")
      %{request | params: params}
    else
      request
    end
  end

  defp put_request_param(nil, key, value), do: [{key, value}]

  defp put_request_param(params, key, value) when is_list(params) do
    key_str = to_string(key)

    filtered =
      Enum.reject(params, fn {existing_key, _existing_value} ->
        to_string(existing_key) == key_str
      end)

    filtered ++ [{key, value}]
  end

  defp put_request_param(params, key, value) when is_map(params) do
    Map.put(params, key, value)
  end

  @doc false
  def subscription_header_list(credential, opts) do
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

  @doc false
  @spec shape_subscription_body(map(), Request.t() | {term(), keyword() | map()}) :: map()
  def shape_subscription_body(body, %Request{} = request) do
    case Request.get_private(request, :req_llm_claude_subscription?) do
      true -> do_shape_subscription_body(body, subscription_opts_from_request(request))
      _ -> body
    end
  end

  def shape_subscription_body(body, {credential, opts}) do
    if claude_subscription?(credential, opts) do
      do_shape_subscription_body(body, opts)
    else
      body
    end
  end

  defp subscription_opts_from_request(%Request{private: private, options: options}) do
    case Map.get(private, :options) do
      opts when is_list(opts) or is_map(opts) -> opts
      _ -> Map.merge(options, private)
    end
  end

  defp do_shape_subscription_body(body, opts) do
    system = map_value(body, :system)
    messages = map_value(body, :messages) || []
    version = claude_subscription_code_version(opts)

    Map.put(body, :system, subscription_system_blocks(system, messages, version))
  end

  defp subscription_system_blocks(system, messages, version) do
    blocks = system_blocks(system)
    blocks = prepend_subscription_identity(blocks)

    case subscription_billing_header(messages, version) do
      nil ->
        blocks

      billing_header ->
        prepend_subscription_billing_header(blocks, billing_header)
    end
  end

  defp system_blocks(nil), do: []
  defp system_blocks(system) when is_list(system), do: Enum.map(system, &text_block/1)
  defp system_blocks(system), do: [text_block(system)]

  defp text_block(block) when is_binary(block), do: %{type: "text", text: block}

  defp text_block(block) when is_map(block) do
    block
    |> Map.put(:type, "text")
    |> Map.put(:text, block_text(block))
  end

  defp text_block(block), do: %{type: "text", text: to_string(block)}

  defp prepend_subscription_identity(blocks) do
    if Enum.any?(blocks, &(block_text(&1) == @claude_subscription_identity)) do
      blocks
    else
      [%{type: "text", text: @claude_subscription_identity} | blocks]
    end
  end

  defp prepend_subscription_billing_header(blocks, billing_header) do
    if Enum.any?(
         blocks,
         &String.contains?(block_text(&1), "x-anthropic-billing-header:")
       ) do
      blocks
    else
      [%{type: "text", text: billing_header} | blocks]
    end
  end

  defp subscription_billing_header(messages, version) when is_list(messages) do
    case first_subscription_user_text(messages) do
      "" ->
        nil

      text ->
        cch = sha256_prefix(text, 5)

        sampled =
          Enum.map_join(
            @claude_subscription_billing_positions,
            "",
            &(String.at(text, &1) || "0")
          )

        suffix =
          sha256_prefix(
            @claude_subscription_billing_salt <> sampled <> version,
            3
          )

        "x-anthropic-billing-header: cc_version=#{version}.#{suffix}; cc_entrypoint=#{@claude_subscription_entrypoint}; cch=#{cch};"
    end
  end

  defp subscription_billing_header(_messages, _version), do: nil

  defp first_subscription_user_text(messages) do
    messages
    |> Enum.find(&(subscription_message_role(&1) == "user"))
    |> subscription_message_text()
  end

  defp subscription_message_role(message) when is_map(message) do
    map_value(message, :role)
  end

  defp subscription_message_role(_message), do: nil

  defp subscription_message_text(nil), do: ""

  defp subscription_message_text(message) when is_map(message) do
    message
    |> map_value(:content)
    |> subscription_content_text()
  end

  defp subscription_message_text(_message), do: ""

  defp subscription_content_text(content) when is_binary(content), do: content

  defp subscription_content_text(content) when is_list(content) do
    content
    |> Enum.find(&(block_type(&1) == "text"))
    |> block_text()
  end

  defp subscription_content_text(_content), do: ""

  defp block_type(block) when is_map(block), do: map_value(block, :type)
  defp block_type(_block), do: nil

  defp block_text(block) when is_map(block), do: map_value(block, :text) || ""
  defp block_text(_block), do: ""

  defp map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp map_value(_map, _key), do: nil

  defp sha256_prefix(value, length) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, length)
  end

  @doc false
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

  @doc false
  def subscription_beta_features(credential, opts) do
    if claude_subscription?(credential, opts) do
      @claude_subscription_betas
    else
      []
    end
  end

  @doc false
  def claude_subscription?(%{kind: :oauth_access_token}, opts) do
    provider_opts = get_option(opts, :provider_options, []) || []

    get_option(opts, :with_claude_subscription) == true or
      get_option(provider_opts, :with_claude_subscription) == true
  end

  def claude_subscription?(_credential, _opts), do: false

  defp claude_subscription_code_version(opts) do
    provider_opts = get_option(opts, :provider_options, []) || []

    get_option(opts, :claude_code_version) ||
      get_option(provider_opts, :claude_code_version) || @claude_subscription_code_version
  end
end

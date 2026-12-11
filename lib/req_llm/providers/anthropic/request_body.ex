defmodule ReqLLM.Providers.Anthropic.RequestBody do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  import ReqLLM.Providers.Anthropic,
    only: [build_tool_search_tool: 1, normalize_tool_choice: 1, tool_to_anthropic_format: 1]

  import ReqLLM.Providers.Anthropic.PromptCaching, only: [maybe_apply_prompt_caching: 2]

  import ReqLLM.Providers.Anthropic.Shared,
    only: [get_api_model_id: 1, get_option: 2, get_option: 3]

  import ReqLLM.Providers.Anthropic.Subscription, only: [shape_subscription_body: 2]

  @body_options ~w(
    temperature top_p stop_sequences thinking output_config
  )a

  @doc false
  @spec build_body(atom(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) :: map()
  def build_body(operation, %LLMDB.Model{} = model, context, opts) do
    model_name = get_api_model_id(model)

    applied_context =
      ReqLLM.ToolCallIdCompat.apply_context(
        ReqLLM.Providers.Anthropic,
        operation,
        model,
        context,
        opts
      )

    body = build_request_body(applied_context, model_name, opts)

    shaped_body =
      case Keyword.get(opts, :credential) do
        nil -> body
        credential -> shape_subscription_body(body, {credential, opts})
      end

    ReqLLM.Schema.apply_property_ordering(shaped_body)
  end

  @doc false
  @spec build_request_body(ReqLLM.Context.t(), String.t(), keyword() | map()) :: map()
  def build_request_body(context, model_name, opts) do
    body_data = ReqLLM.Providers.Anthropic.Context.encode_request(context, %{model: model_name})

    max_tokens =
      case get_option(opts, :max_tokens) do
        nil -> default_max_tokens(model_name)
        v -> v
      end

    body_data
    |> add_basic_options(opts)
    |> maybe_put(:stream, get_option(opts, :stream))
    |> Map.put(:max_tokens, max_tokens)
    |> maybe_add_tools(opts)
    |> maybe_apply_prompt_caching(opts)
    |> maybe_add_output_format(opts)
  end

  defp add_basic_options(body, request_options) do
    body =
      Enum.reduce(@body_options, body, fn key, acc ->
        maybe_put(acc, key, request_options[key])
      end)

    body
    |> maybe_put(:top_k, request_options[:anthropic_top_k])
    |> maybe_put(:metadata, request_options[:anthropic_metadata])
  end

  defp maybe_add_tools(body, options) do
    tools = get_option(options, :tools, [])
    provider_opts = get_option(options, :provider_options, [])

    web_search_config =
      get_option(options, :web_search) || get_option(provider_opts, :web_search)

    web_fetch_config =
      get_option(options, :web_fetch) || get_option(provider_opts, :web_fetch)

    tool_search_config =
      get_option(options, :tool_search) || get_option(provider_opts, :tool_search)

    formatted_tools =
      if is_list(tools) and tools != [],
        do: Enum.map(tools, &tool_to_anthropic_format/1),
        else: []

    server_tools =
      [
        if(is_map(web_search_config), do: build_web_search_tool(web_search_config)),
        if(is_map(web_fetch_config), do: build_web_fetch_tool(web_fetch_config))
      ]
      |> Enum.reject(&is_nil/1)

    search_tools =
      if is_map(tool_search_config), do: [build_tool_search_tool(tool_search_config)], else: []

    all_tools = search_tools ++ formatted_tools ++ server_tools

    case all_tools do
      [] ->
        body

      tools_list ->
        body = Map.put(body, :tools, tools_list)

        case get_option(options, :tool_choice) do
          nil -> body
          choice -> Map.put(body, :tool_choice, normalize_tool_choice(choice))
        end
    end
  end

  defp build_web_search_tool(config) when is_map(config) do
    base_tool = %{
      type: "web_search_20250305",
      name: "web_search"
    }

    base_tool
    |> maybe_put_server_tool_opt(:max_uses, get_server_tool_opt(config, :max_uses))
    |> maybe_put_server_tool_opt(
      :allowed_domains,
      get_server_tool_opt(config, :allowed_domains)
    )
    |> maybe_put_server_tool_opt(
      :blocked_domains,
      get_server_tool_opt(config, :blocked_domains)
    )
    |> maybe_put_server_tool_opt(:user_location, get_server_tool_opt(config, :user_location))
  end

  # Builds a web fetch tool definition for Anthropic API.
  #
  # ## Parameters
  #   * `config` - Map with optional keys:
  #     * `:max_uses` - Integer limiting the number of fetches per request
  #     * `:allowed_domains` - List of domains to include
  #     * `:blocked_domains` - List of domains to exclude
  #     * `:max_content_tokens` - Maximum content length in tokens
  #     * `:citations` - Map with `:enabled` boolean

  defp build_web_fetch_tool(config) when is_map(config) do
    base_tool = %{
      type: "web_fetch_20260209",
      name: "web_fetch"
    }

    base_tool
    |> maybe_put_server_tool_opt(:max_uses, get_server_tool_opt(config, :max_uses))
    |> maybe_put_server_tool_opt(
      :allowed_domains,
      get_server_tool_opt(config, :allowed_domains)
    )
    |> maybe_put_server_tool_opt(
      :blocked_domains,
      get_server_tool_opt(config, :blocked_domains)
    )
    |> maybe_put_server_tool_opt(
      :max_content_tokens,
      get_server_tool_opt(config, :max_content_tokens)
    )
    |> maybe_put_server_tool_opt(:citations, get_server_tool_opt(config, :citations))
  end

  defp get_server_tool_opt(config, key) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp maybe_put_server_tool_opt(tool, _key, nil), do: tool
  defp maybe_put_server_tool_opt(tool, key, value), do: Map.put(tool, key, value)

  defp default_max_tokens(_model_name), do: 1024

  defp maybe_add_output_format(body, opts) do
    provider_opts = get_option(opts, :provider_options, [])

    output_format =
      get_option(opts, :output_format) || get_option(provider_opts, :output_format)

    case output_format do
      nil ->
        body

      format ->
        Map.update(body, :output_config, %{format: format}, fn
          config when is_list(config) -> config |> Map.new() |> Map.put(:format, format)
          config -> Map.put(config, :format, format)
        end)
    end
  end
end

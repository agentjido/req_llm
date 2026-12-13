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

    web_search = provider_option(options, provider_opts, :web_search)
    web_fetch = provider_option(options, provider_opts, :web_fetch)
    tool_search = provider_option(options, provider_opts, :tool_search)

    formatted = if is_list(tools), do: Enum.map(tools, &tool_to_anthropic_format/1), else: []

    server =
      optional_tool(web_search, &build_web_search_tool/1) ++
        optional_tool(web_fetch, &build_web_fetch_tool/1)

    all_tools = optional_tool(tool_search, &build_tool_search_tool/1) ++ formatted ++ server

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

  defp provider_option(options, provider_opts, key),
    do: get_option(options, key) || get_option(provider_opts, key)

  defp optional_tool(config, encode) when is_map(config), do: [encode.(config)]
  defp optional_tool(_, _), do: []

  defp build_web_search_tool(config) do
    server_tool(config, "web_search", "web_search_20250305", [:user_location])
  end

  defp build_web_fetch_tool(config) do
    server_tool(config, "web_fetch", "web_fetch_20260209", [:max_content_tokens, :citations])
  end

  defp server_tool(config, name, type, extra_keys) do
    keys = [:max_uses, :allowed_domains, :blocked_domains | extra_keys]

    Enum.reduce(keys, %{name: name, type: type}, fn key, tool ->
      maybe_put(tool, key, Map.get(config, key) || Map.get(config, Atom.to_string(key)))
    end)
  end

  defp default_max_tokens(_model_name), do: 1024

  defp maybe_add_output_format(body, opts) do
    provider_opts = get_option(opts, :provider_options, [])

    output_format = provider_option(opts, provider_opts, :output_format)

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

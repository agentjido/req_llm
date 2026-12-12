defmodule ReqLLM.Providers.OpenAI.ChatAPI.Request do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  @doc false
  @spec build_body(term(), String.t(), keyword(), atom()) :: map()
  def build_body(context, model_name, opts, operation) do
    request_options = opts |> Map.new() |> Map.to_list()

    model =
      case Keyword.get(request_options, :req_llm_model) do
        %LLMDB.Model{} = existing -> existing
        _other -> %LLMDB.Model{provider: :openai, id: model_name}
      end

    body = ReqLLM.Provider.Defaults.default_build_body(operation, model, context, request_options)

    case operation do
      :embedding ->
        add_embedding_options(body, request_options)

      _ ->
        body
        |> add_token_limits(model_name, request_options)
        |> AdapterHelpers.add_stream_options(request_options)
        |> maybe_put(:reasoning_effort, request_options[:reasoning_effort])
        |> add_provider_options(request_options)
        |> AdapterHelpers.translate_tool_choice_format()
        |> AdapterHelpers.add_strict_to_tools()
    end
  end

  defp add_embedding_options(body, request_options) do
    body
    |> maybe_put(:dimensions, request_options[:dimensions])
    |> maybe_put(:encoding_format, request_options[:encoding_format])
  end

  defp add_token_limits(body, model_name, request_options) do
    body =
      Map.drop(body, [
        :max_tokens,
        :max_completion_tokens,
        "max_tokens",
        "max_completion_tokens"
      ])

    if completion_token_limit_model?(model_name) do
      maybe_put(
        body,
        :max_completion_tokens,
        request_options[:max_completion_tokens] || request_options[:max_tokens]
      )
    else
      body
      |> maybe_put(:max_tokens, request_options[:max_tokens])
      |> maybe_put(:max_completion_tokens, request_options[:max_completion_tokens])
    end
  end

  defp completion_token_limit_model?("gpt-5-chat-latest"), do: false
  defp completion_token_limit_model?(<<"gpt-5", _::binary>>), do: true
  defp completion_token_limit_model?(<<"gpt-4.1", _::binary>>), do: true
  defp completion_token_limit_model?(<<"o1", _::binary>>), do: true
  defp completion_token_limit_model?(<<"o3", _::binary>>), do: true
  defp completion_token_limit_model?(<<"o4", _::binary>>), do: true
  defp completion_token_limit_model?(_model_name), do: false

  defp add_provider_options(body, opts) do
    provider = provider_options(opts)

    body
    |> maybe_put(:service_tier, opts[:service_tier] || provider[:service_tier])
    |> maybe_put(:prompt_cache_key, provider[:prompt_cache_key])
    |> maybe_put(:prompt_cache_options, provider[:prompt_cache_options])
    |> maybe_put(:verbosity, normalize_verbosity(provider[:verbosity]))
    |> add_response_format(provider)
    |> AdapterHelpers.add_parallel_tool_calls(opts, provider)
    |> maybe_put(:logprobs, provider[:openai_logprobs])
    |> maybe_put(:top_logprobs, provider[:openai_top_logprobs])
    |> maybe_put(:modalities, opts[:modalities] || provider[:modalities])
    |> maybe_put(:audio, opts[:audio] || provider[:audio])
    |> add_web_search_options(opts, provider)
  end

  defp normalize_verbosity(nil), do: nil
  defp normalize_verbosity(verbosity) when is_atom(verbosity), do: Atom.to_string(verbosity)
  defp normalize_verbosity(verbosity) when is_binary(verbosity), do: verbosity

  defp add_response_format(body, provider_options) do
    response_format = provider_options[:response_format]

    normalized =
      case response_format do
        %{type: "json_schema", json_schema: %{schema: schema}} = format when is_list(schema) ->
          put_in(format, [:json_schema, :schema], ReqLLM.Schema.to_json(schema))

        %{"type" => "json_schema", "json_schema" => %{"schema" => schema}} = format
        when is_list(schema) ->
          json_schema = Map.put(format["json_schema"], "schema", ReqLLM.Schema.to_json(schema))
          %{format | "json_schema" => json_schema}

        _other ->
          response_format
      end

    body
    |> Map.drop(["response_format", :response_format])
    |> maybe_put(:response_format, normalized)
  end

  # An empty map selects the default Chat Completions web search settings.
  defp add_web_search_options(body, request_options, provider_options) do
    case request_options[:web_search_options] || provider_options[:web_search_options] do
      nil -> body
      options when is_map(options) -> Map.put(body, :web_search_options, options)
      options when is_list(options) -> Map.put(body, :web_search_options, Map.new(options))
    end
  end

  defp provider_options(request_options) do
    case request_options[:provider_options] do
      nil -> []
      options when is_list(options) -> options
      options when is_map(options) -> Map.to_list(options)
    end
  end
end

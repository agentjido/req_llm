defmodule ReqLLM.Provider.HTTPRequest do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]

  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.Options

  @transport_option_keys [
    :total_timeout,
    :max_retries,
    :retry_statuses,
    :retry,
    :retry_delay,
    :on_retry,
    :pool_timeout,
    :request_timeout,
    :pool_strategy,
    :receive_timeout,
    :telemetry_context
  ]

  @hook_keys [:before_attempt, :on_finch_request, :post_decode]
  @stream_keys @transport_option_keys ++ [:connect_options, :inet6, :pool_max_idle_time, :adapter]
  @stream_excluded [:headers, :params | @hook_keys]

  @spec valid_execution_base_url?(term()) :: boolean()
  def valid_execution_base_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["https", "http"] and is_binary(host) and host != "" ->
        not String.contains?(url, ["{", "}"])

      _ ->
        false
    end
  end

  def valid_execution_base_url?(_), do: false

  @spec valid_execution_path?(term()) :: boolean()
  def valid_execution_path?(<<"/", first, _::binary>> = path) when first != ?/ do
    not String.contains?(path, ["?", "#", "{", "}", "..", "\\"])
  end

  def valid_execution_path?(_), do: false

  @spec extract_http_options(keyword()) :: map()
  def extract_http_options(opts) when is_list(opts) do
    Map.new(Keyword.get(opts, :http_options) || [])
  end

  @doc "Merge caller overrides with the prepared provider request. Keep hooks out of pool options."
  def stream_request(%Request{} = request, opts) do
    supplied = opts[:http_options] || []

    options =
      if overrides?(request.options, opts, supplied) do
        http = extract_http_options(opts)
        transport_options(request.options, opts, Map.delete(http, :params), @stream_keys)
      else
        request.options
      end

    hook =
      request.on_finch_request || options[:on_finch_request] || opts[:on_finch_request] ||
        supplied[:on_finch_request]

    %{request | options: Map.delete(options, :on_finch_request), on_finch_request: hook}
  end

  defp overrides?(current, opts, supplied) do
    Enum.any?(opts, fn {key, value} ->
      key in @stream_keys and Map.fetch(current, key) !== {:ok, value}
    end) or
      Enum.any?(supplied, fn {key, value} ->
        key not in @stream_excluded and Map.fetch(current, key) !== {:ok, value}
      end)
  end

  defp transport_options(defaults, opts, http, keys) do
    defaults
    |> Map.merge(Map.new(Keyword.take(opts, keys)))
    |> Map.merge(Map.drop(http, [:headers | @hook_keys]))
  end

  defp finch_hook(opts, http),
    do: Keyword.get(opts, :on_finch_request) || Map.get(http, :on_finch_request)

  @spec with_hooks(Request.t(), keyword(), map()) :: Request.t()
  def with_hooks(%Request{} = request, opts, http_options) do
    before = Map.get(http_options, :before_attempt)

    %{
      request
      | before_attempt:
          if(request.before_attempt,
            do: List.wrap(request.before_attempt) ++ List.wrap(before),
            else: before
          ),
        on_finch_request: finch_hook(opts, http_options),
        post_decode: Map.get(http_options, :post_decode)
    }
  end

  @spec strip_stream_request_options(keyword()) :: keyword()
  def strip_stream_request_options(opts) when is_list(opts) do
    opts
    |> Options.strip_stream_request_options()
    |> Keyword.delete(:finch_name)
  end

  @spec validate_provider(module() | atom(), LLMDB.Model.t()) :: :ok | {:error, Exception.t()}
  def validate_provider(provider_or_mod, %LLMDB.Model{provider: provider})
      when is_atom(provider_or_mod) do
    if Code.ensure_loaded?(provider_or_mod) do
      if function_exported?(provider_or_mod, :provider_id, 0) and
           provider != provider_or_mod.provider_id() do
        {:error, InvalidProvider.exception(provider: provider)}
      else
        :ok
      end
    else
      if provider == provider_or_mod do
        :ok
      else
        {:error, InvalidProvider.exception(provider: provider)}
      end
    end
  end

  @spec maybe_append_accept_sse(Request.headers(), boolean()) :: Request.headers()
  defp maybe_append_accept_sse(headers, true), do: headers ++ [{"accept", "text/event-stream"}]
  defp maybe_append_accept_sse(headers, _stream?), do: headers

  @doc false
  def stream_receive_timeout(fallback \\ 30_000) do
    Application.get_env(
      :req_llm,
      :stream_receive_timeout,
      Application.get_env(:req_llm, :receive_timeout, fallback)
    )
  end

  @spec default_chat_receive_timeout(term(), boolean()) :: pos_integer()
  def default_chat_receive_timeout(_body, false), do: 30_000

  def default_chat_receive_timeout(body, true) do
    if thinking_enabled?(body) do
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
    else
      stream_receive_timeout()
    end
  end

  @spec base_private(module(), LLMDB.Model.t(), atom(), keyword(), map()) :: map()
  def base_private(provider_mod, model, operation, opts, extra \\ %{})
      when is_atom(provider_mod) and is_list(opts) and is_map(extra) do
    %{
      model: model,
      req_llm_model: model,
      operation: operation,
      options: opts,
      provider_mod: provider_mod,
      telemetry_original_opts: Keyword.get(opts, :telemetry_original_opts),
      req_llm_pricing_context: Keyword.get(opts, :pricing_context),
      fixture: Keyword.get(opts, :fixture)
    }
    |> Map.merge(extra)
  end

  @spec build(keyword()) :: Request.t()
  def build(config) when is_list(config) do
    opts = Keyword.get(config, :opts, [])
    transport = Keyword.get(config, :transport_opts, opts)
    http_options = Keyword.get_lazy(config, :http_options, fn -> extract_http_options(opts) end)
    default_timeout = Keyword.get(config, :default_timeout, 30_000)
    stream? = Keyword.get(config, :stream, false) == true

    headers =
      config
      |> Keyword.get(:headers, [])
      |> maybe_append_accept_sse(stream?)
      |> maybe_append_custom_headers(
        http_options,
        Keyword.get(config, :append_custom_headers, true)
      )

    default_options = Keyword.get(config, :default_options, %{})
    extra_request_options = Keyword.get(config, :request_options, %{})

    request_options =
      default_options
      |> Map.put(:receive_timeout, default_timeout)
      |> transport_options(transport, http_options, @transport_option_keys)
      |> maybe_put_default_pool_timeout(
        default_timeout,
        Keyword.get(config, :default_pool_timeout, false)
      )
      |> Map.merge(extra_request_options)

    Request.new(%{
      method: Keyword.get(config, :method, :post),
      base_url: config[:base_url],
      url: config[:url],
      params: config[:params],
      body: config[:body],
      before_attempt: config[:before_attempt],
      headers: headers,
      options: request_options,
      private: Keyword.get(config, :private, %{})
    })
    |> with_hooks(opts, http_options)
  end

  defp maybe_append_custom_headers(headers, http_options, true) do
    headers ++ extract_custom_headers(http_options)
  end

  defp maybe_append_custom_headers(headers, _http_options, false), do: headers

  defp maybe_put_default_pool_timeout(request_options, default_timeout, true) do
    Map.put_new(request_options, :pool_timeout, default_timeout)
  end

  defp maybe_put_default_pool_timeout(request_options, _default_timeout, false) do
    request_options
  end

  defp thinking_enabled?(%{"thinking" => %{"type" => "enabled"}}), do: true
  defp thinking_enabled?(%{thinking: %{type: "enabled"}}), do: true
  defp thinking_enabled?(%{"generationConfig" => %{"thinkingConfig" => _}}), do: true
  defp thinking_enabled?(%{generationConfig: %{thinkingConfig: _}}), do: true
  defp thinking_enabled?(_body), do: false
end

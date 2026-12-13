defmodule ReqLLM.HTTP.Pool do
  @moduledoc """
  Unified `Finch` connection pool configuration, dynamic startup, and error guards.

  Consolidates `pool_options/1` (normalized Finch pool options), HTTP proxy
  `:passive` socket mode normalization, IPv6 `:inet6` detection, deterministic
  `:global.trans`-guarded `Finch.start_pool/3` startup, the Finch #265 >64KB
  HTTP/1+HTTP/2 body size guard, `pool_timeout` clamping, and NimblePool checkout exit
  timeout rescue.
  """

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Request

  @default_protocols [:http1]
  @default_receive_timeout 30_000
  @default_infinite_pool_timeout 30_000
  @http2_body_limit 65_535
  @valid_connect_option_keys [
    :timeout,
    :protocols,
    :transport_opts,
    :proxy_headers,
    :proxy,
    :client_settings,
    :hostname,
    :protocol
  ]

  @doc """
  Builds `Finch` pool options from request HTTP options.

  Supports `:connect_options` (`:timeout`, `:protocols`, `:transport_opts`,
  `:proxy_headers`, `:proxy`, `:client_settings`, `:hostname`), `:inet6`, and
  `:pool_max_idle_time`.
  """
  @spec pool_options(map() | keyword()) :: keyword()
  def pool_options(options) when is_list(options) do
    options |> Map.new() |> pool_options()
  end

  def pool_options(options) when is_map(options) do
    connect_options = options |> Map.get(:connect_options, []) |> normalize_connect_options!()
    inet6_options = options |> Map.take([:inet6]) |> Enum.to_list()
    pool_options = options |> Map.take([:pool_max_idle_time]) |> Enum.to_list()

    transport_opts =
      connect_options
      |> Keyword.take([:timeout])
      |> Kernel.++(inet6_options)
      |> Keyword.merge(Keyword.get(connect_options, :transport_opts, []))

    conn_opts =
      connect_options
      |> Keyword.take([:hostname, :proxy, :proxy_headers, :client_settings])
      |> maybe_put_transport_opts(transport_opts)

    protocols = resolve_protocols(connect_options)

    pool_options ++ [protocols: protocols] ++ maybe_put_conn_opts(conn_opts)
  end

  @doc """
  Prepares a `Finch.Request` for execution against `finch_name`.

  Returns `{:ok, updated_finch_request, dynamic_pool_options | nil}` or
  `{:error, {:http2_body_too_large, body_size, protocols}}`.
  """
  @spec prepare_request(Finch.Request.t(), map(), atom()) ::
          {:ok, Finch.Request.t(), keyword() | nil}
          | {:error, {:http2_body_too_large, non_neg_integer(), [atom()]}}
  def prepare_request(%Finch.Request{} = finch_request, request_options, finch_name)
      when is_map(request_options) and is_atom(finch_name) do
    {finch_request, effective_options} = maybe_apply_ipv6(finch_request, request_options)

    {finch_request, pool_opts} =
      configure_connection_pool(finch_request, effective_options, finch_name)

    case validate_http2_body_size(finch_request, pool_opts, finch_name) do
      :ok -> {:ok, finch_request, pool_opts}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Ensures a dynamically configured `Finch` pool is started under `:global.trans/3`.
  """
  @spec ensure_pool(atom(), Finch.Request.t() | Finch.Pool.t(), keyword()) ::
          :ok | {:error, Finch.Error.t()}
  def ensure_pool(finch_name, %Finch.Request{} = finch_request, pool_opts) do
    ensure_pool(finch_name, request_pool(finch_request), pool_opts)
  end

  def ensure_pool(finch_name, %Finch.Pool{} = pool, pool_opts)
      when is_atom(finch_name) and is_list(pool_opts) do
    if Process.whereis(finch_name) do
      case Finch.find_pool(finch_name, pool) do
        {:ok, _pid} ->
          :ok

        :error ->
          :global.trans(
            {{__MODULE__, finch_name, pool}, self()},
            fn -> Finch.start_pool(finch_name, pool, pool_opts) end,
            [node()]
          )
      end
    else
      {:error, Finch.Error.exception(:pool_not_available)}
    end
  end

  @doc """
  Resolves `{finch_name, finch_request_options, build_options}` from request options.

  Clamps `receive_timeout: :infinity` to `30_000` for `:pool_timeout` when no
  explicit `:pool_timeout` is configured.
  """
  @spec resolve_finch_options(map(), keyword()) :: {atom(), keyword(), keyword()}
  def resolve_finch_options(request_options, extra_opts \\ []) when is_map(request_options) do
    {finch_name, nested} = split_finch_option(Map.get(request_options, :finch))

    receive_timeout =
      extra_opts
      |> fetch_finch_opt(request_options, nested, :receive_timeout, @default_receive_timeout)
      |> validate_timeout!(:receive_timeout)

    default_pool_timeout = default_pool_timeout(receive_timeout)

    pool_timeout =
      fetch_finch_opt(extra_opts, request_options, nested, :pool_timeout, default_pool_timeout)
      |> validate_timeout!(:pool_timeout)

    request_timeout =
      fetch_finch_opt(extra_opts, request_options, nested, :request_timeout)
      |> validate_optional_timeout!(:request_timeout)

    pool_strategy = fetch_finch_opt(extra_opts, request_options, nested, :pool_strategy)

    finch_request_opts =
      [pool_timeout: pool_timeout, receive_timeout: receive_timeout]
      |> maybe_put_kw(:request_timeout, request_timeout)
      |> maybe_put_kw(:pool_strategy, pool_strategy)

    {finch_name, finch_request_opts, build_options(request_options, nested)}
  end

  @doc false
  def build_options(request_options) do
    {_, nested} = split_finch_option(request_options[:finch])
    build_options(request_options, nested)
  end

  defp build_options(request_options, nested) do
    []
    |> maybe_put_kw(:unix_socket, Map.get(request_options, :unix_socket, nested[:unix_socket]))
    |> maybe_put_kw(:pool_tag, nested[:pool_tag])
  end

  @doc """
  Normalizes `:proxy` socket mode to `:passive` for plain `:http` connections.
  """
  @spec proxy_connection_options(Finch.Request.t() | map(), keyword()) :: keyword()
  def proxy_connection_options(%{scheme: scheme}, connect_options)
      when scheme in [:http, "http"] do
    case Keyword.get(connect_options, :proxy) do
      {proxy_scheme, address, port, proxy_opts} when is_list(proxy_opts) ->
        Keyword.put(
          connect_options,
          :proxy,
          {proxy_scheme, address, port, Keyword.put(proxy_opts, :mode, :passive)}
        )

      _other ->
        connect_options
    end
  end

  def proxy_connection_options(_request, connect_options), do: connect_options

  @doc """
  Validates against Finch issue #265 (>64KB bodies on mixed HTTP/1+HTTP/2 pools).
  """
  @spec validate_http2_body_size(Finch.Request.t(), keyword() | nil, atom()) ::
          :ok | {:error, {:http2_body_too_large, non_neg_integer(), [atom()]}}
  def validate_http2_body_size(%Finch.Request{} = finch_request, pool_opts \\ nil, finch_name) do
    body_size = request_body_size(finch_request.body)

    if body_size > @http2_body_limit do
      case get_pool_protocols(finch_request, pool_opts, finch_name) do
        {:ok, protocols} ->
          if :http1 in protocols and :http2 in protocols do
            {:error, {:http2_body_too_large, body_size, protocols}}
          else
            :ok
          end

        {:error, _reason} ->
          :ok
      end
    else
      :ok
    end
  end

  @doc """
  Executes `fun` and converts NimblePool checkout exit `RuntimeError`s
  into `{:error, %ReqLLM.Error.API.Request{}}`.
  """
  @spec with_nimble_pool_rescue(term(), (-> term())) :: term()
  def with_nimble_pool_rescue(request_body, fun) when is_function(fun, 0) do
    fun.()
  rescue
    exception in RuntimeError ->
      if finch_pool_timeout?(__STACKTRACE__) do
        {:error,
         RequestError.exception(
           reason: Exception.message(exception),
           request_body: normalize_error_request_body(request_body),
           cause: exception
         )}
      else
        reraise exception, __STACKTRACE__
      end
  end

  @doc false
  @spec http2_body_size_error(non_neg_integer(), [atom()], term()) :: Exception.t()
  def http2_body_size_error(body_size, protocols, request_body) do
    RequestError.exception(
      reason:
        "Request body size (#{body_size} bytes) exceeds 64KB HTTP/2 frame limit " <>
          "for pool configured with protocols #{inspect(protocols)}. " <>
          "Configure connect_options: [protocols: [:http1]] or [:http2].",
      request_body: normalize_error_request_body(request_body)
    )
  end

  @doc false
  @spec normalize_error_request_body(term()) :: binary() | nil
  def normalize_error_request_body(body) when is_binary(body), do: body

  def normalize_error_request_body(body) when is_list(body) do
    IO.iodata_to_binary(body)
  rescue
    _ -> nil
  end

  def normalize_error_request_body(_other), do: nil

  @doc """
  Derives the `Finch.Pool` struct for a `Finch.Request`.
  """
  @spec request_pool(Finch.Request.t()) :: Finch.Pool.t()
  def request_pool(%Finch.Request{scheme: scheme, unix_socket: unix_socket, pool_tag: tag})
      when is_binary(unix_socket) do
    Finch.Pool.from_name({scheme, {:local, unix_socket}, 0, tag})
  end

  def request_pool(%Finch.Request{scheme: scheme, host: host, port: port, pool_tag: tag}) do
    Finch.Pool.from_name({scheme, host, port, tag})
  end

  defp maybe_apply_ipv6(%Finch.Request{host: host} = finch_request, request_options)
       when is_binary(host) do
    if String.contains?(host, ":") do
      updated_options = Map.put_new(request_options, :inet6, true)

      uri = %URI{
        scheme: Atom.to_string(finch_request.scheme),
        host: host,
        port: finch_request.port
      }

      host_header = Request.host_header(uri)
      updated_headers = put_new_finch_header(finch_request.headers, "host", host_header)
      {%{finch_request | headers: updated_headers}, updated_options}
    else
      {finch_request, request_options}
    end
  end

  defp maybe_apply_ipv6(finch_request, request_options), do: {finch_request, request_options}

  defp put_new_finch_header(headers, _name, nil), do: headers

  defp put_new_finch_header(headers, name, value) do
    if Enum.any?(headers, fn {k, _v} -> String.downcase(k, :ascii) == name end) do
      headers
    else
      headers ++ [{name, value}]
    end
  end

  defp configure_connection_pool(finch_request, request_options, finch_name) do
    if custom_pool_options?(request_options) do
      connect_options =
        request_options
        |> Map.get(:connect_options, [])
        |> normalize_connect_options!()
        |> then(&proxy_connection_options(finch_request, &1))

      pool_opts =
        finch_request
        |> configured_pool_options(finch_name)
        |> Keyword.drop([:conn_opts, :protocols])
        |> Keyword.merge(
          request_options
          |> Map.put(:connect_options, connect_options)
          |> pool_options()
        )

      hash = :crypto.hash(:sha256, :erlang.term_to_binary(pool_opts))
      base_tag = finch_request.pool_tag || :default
      pool_tag = {:req_llm, base_tag, hash}

      {%{finch_request | pool_tag: pool_tag}, pool_opts}
    else
      {finch_request, nil}
    end
  end

  defp custom_pool_options?(options) do
    connect_options = Map.get(options, :connect_options)

    non_empty_collection?(connect_options) or
      Map.get(options, :inet6) == true or
      Map.has_key?(options, :pool_max_idle_time)
  end

  defp non_empty_collection?(val) when is_list(val), do: val != []
  defp non_empty_collection?(val) when is_map(val), do: map_size(val) > 0
  defp non_empty_collection?(_other), do: false

  defp configured_pool_options(finch_request, finch_name) do
    case fetch_configured_pool(finch_request, finch_name) do
      {:ok, pool_config} -> Enum.to_list(pool_config)
      :error -> []
    end
  end

  defp fetch_configured_pool(finch_request, finch_name) do
    config = ReqLLM.Application.get_finch_config()

    with true <- Keyword.keyword?(config),
         true <- Keyword.get(config, :name, ReqLLM.Finch) == finch_name,
         pools when is_map(pools) <- Keyword.get(config, :pools, %{}),
         pool_config when not is_nil(pool_config) <- matching_pool_config(pools, finch_request) do
      {:ok, pool_config}
    else
      _other -> :error
    end
  rescue
    _ -> :error
  end

  defp fetch_finch_opt(extra_opts, request_options, nested, key, default \\ nil) do
    Keyword.get(extra_opts, key, Map.get(request_options, key, Keyword.get(nested, key, default)))
  end

  defp normalize_connect_options!(nil), do: []

  defp normalize_connect_options!(connect_options) when is_map(connect_options) do
    connect_options |> Map.to_list() |> normalize_connect_options!()
  end

  defp normalize_connect_options!(connect_options) when is_list(connect_options) do
    unless Keyword.keyword?(connect_options) do
      raise ArgumentError,
            "connect_options must be a keyword list, got: #{inspect(connect_options)}"
    end

    invalid_keys = Keyword.keys(connect_options) -- @valid_connect_option_keys

    if invalid_keys != [] do
      raise ArgumentError, "unknown connect_options keys: #{inspect(invalid_keys)}"
    end

    connect_options
  end

  defp normalize_connect_options!(other) do
    raise ArgumentError,
          "connect_options must be a keyword list or map, got: #{inspect(other)}"
  end

  defp resolve_protocols(connect_options) do
    case Keyword.fetch(connect_options, :protocols) do
      {:ok, protocols} ->
        protocols

      :error ->
        case Keyword.fetch(connect_options, :protocol) do
          {:ok, protocol} -> [protocol]
          :error -> @default_protocols
        end
    end
  end

  defp maybe_put_transport_opts(conn_opts, []), do: conn_opts

  defp maybe_put_transport_opts(conn_opts, transport_opts),
    do: conn_opts ++ [transport_opts: transport_opts]

  defp maybe_put_conn_opts([]), do: []
  defp maybe_put_conn_opts(conn_opts), do: [conn_opts: conn_opts]

  defp split_finch_option(nil), do: {ReqLLM.Application.finch_name(), []}
  defp split_finch_option(name) when is_atom(name), do: {name, []}

  defp split_finch_option(options) when is_list(options) do
    if Keyword.keyword?(options) do
      {name, rest} = Keyword.pop(options, :name)
      {name || ReqLLM.Application.finch_name(), rest}
    else
      raise Parameter.exception(
              parameter: "finch option must be an atom or keyword list, got: #{inspect(options)}"
            )
    end
  end

  defp split_finch_option(other) do
    raise Parameter.exception(
            parameter: "finch option must be an atom or keyword list, got: #{inspect(other)}"
          )
  end

  defp get_pool_protocols(_finch_request, pool_opts, _finch_name) when is_list(pool_opts) do
    {:ok, pool_protocols(pool_opts)}
  end

  defp get_pool_protocols(finch_request, nil, finch_name) do
    case fetch_configured_pool(finch_request, finch_name) do
      {:ok, pool_config} -> {:ok, pool_protocols(pool_config)}
      :error -> {:error, :no_pool_config}
    end
  end

  defp matching_pool_config(pools, finch_request) do
    target_pool = request_pool(finch_request)

    Enum.find_value(pools, fn
      {:default, _pool_config} ->
        nil

      {destination, pool_config} ->
        if pool_matches?(destination, target_pool), do: pool_config
    end) || Map.get(pools, :default)
  end

  defp pool_matches?(%Finch.Pool{} = destination, target_pool), do: destination == target_pool

  defp pool_matches?(destination, target_pool) when is_binary(destination) do
    Finch.Pool.new(destination) == target_pool
  rescue
    _ -> false
  end

  defp pool_matches?({scheme, {:local, path}}, target_pool)
       when is_atom(scheme) and is_binary(path) do
    Finch.Pool.new({scheme, {:local, path}}) == target_pool
  end

  defp pool_matches?(_destination, _target_pool), do: false

  defp pool_protocols(pool_config) when is_list(pool_config) do
    Keyword.get(pool_config, :protocols, @default_protocols)
  end

  defp pool_protocols(pool_config) when is_map(pool_config) do
    Map.get(pool_config, :protocols, @default_protocols)
  end

  defp pool_protocols(_pool_config), do: @default_protocols

  defp request_body_size(nil), do: 0
  defp request_body_size({:stream, _stream}), do: 0
  defp request_body_size(body) when is_binary(body) or is_list(body), do: IO.iodata_length(body)
  defp request_body_size(_other), do: 0

  @doc false
  def default_pool_timeout(:infinity), do: @default_infinite_pool_timeout
  def default_pool_timeout(timeout), do: timeout

  defp validate_optional_timeout!(nil, _key), do: nil
  defp validate_optional_timeout!(timeout, key), do: validate_timeout!(timeout, key)

  defp validate_timeout!(:infinity, _key), do: :infinity
  defp validate_timeout!(timeout, _key) when is_integer(timeout) and timeout >= 0, do: timeout

  defp validate_timeout!(timeout, key) do
    raise Parameter.exception(
            parameter:
              "#{key} must be a non-negative integer or :infinity, got: #{inspect(timeout)}"
          )
  end

  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, key, value), do: Keyword.put(opts, key, value)

  defp finch_pool_timeout?([{NimblePool, :exit!, 3, _} | stacktrace]) do
    Enum.any?(stacktrace, fn
      {Finch.HTTP1.Pool, :request, 6, _} -> true
      _other -> false
    end)
  end

  defp finch_pool_timeout?(_stacktrace), do: false
end

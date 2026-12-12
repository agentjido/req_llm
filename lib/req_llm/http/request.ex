defmodule ReqLLM.HTTP.Request do
  @moduledoc """
  Finch-native HTTP request representation and builder helpers.

  Carries transport attributes (`method`, `url`, `base_url`, `params`, `headers`,
  `body`), per-attempt lifecycle hooks (`before_attempt`, `on_finch_request`,
  `post_decode`), HTTP execution `options`, and `private` metadata.
  """

  alias ReqLLM.HTTP.Response

  @sensitive_header_names ~w(
    authorization proxy-authorization xi-api-key x-api-key x-goog-api-key x-amz-security-token
    anthropic-api-key openai-api-key x-auth-token bearer
    api-key access-token cookie set-cookie
    anthropic-organization-id openai-organization
  )

  @doc false
  @spec sensitive_header_names() :: [String.t()]
  def sensitive_header_names, do: @sensitive_header_names

  @struct_keys [
    :method,
    :url,
    :base_url,
    :params,
    :headers,
    :body,
    :before_attempt,
    :on_finch_request,
    :post_decode,
    :options,
    :private
  ]

  @standard_methods %{
    "get" => :get,
    "post" => :post,
    "put" => :put,
    "patch" => :patch,
    "delete" => :delete,
    "head" => :head,
    "options" => :options,
    "query" => :query
  }

  @type method ::
          :get
          | :post
          | :put
          | :patch
          | :delete
          | :head
          | :options
          | :query
          | String.t()

  @type header :: {String.t(), String.t()}
  @type headers :: [header()]
  @type param_entry :: {atom() | String.t(), term()}
  @type params :: [param_entry()] | map()
  @type base_url :: String.t() | URI.t() | (-> String.t() | URI.t()) | nil
  @type body :: iodata() | {:stream, Enumerable.t()} | Enumerable.t() | nil
  @type before_attempt_fun :: (t() -> t() | {:ok, t()} | {:error, term()})
  @type before_attempt :: nil | before_attempt_fun() | [before_attempt_fun()]
  @type on_finch_request_fun :: (Finch.Request.t() -> Finch.Request.t())
  @type on_finch_request :: nil | on_finch_request_fun() | [on_finch_request_fun()]
  @type post_decode_fun ::
          (Response.t() -> Response.t() | {:ok, Response.t()} | {:error, term()})
  @type post_decode :: nil | post_decode_fun() | [post_decode_fun()]

  @type t :: %__MODULE__{
          method: method(),
          url: String.t() | URI.t() | nil,
          base_url: base_url(),
          params: params(),
          headers: headers(),
          body: body(),
          before_attempt: before_attempt(),
          on_finch_request: on_finch_request(),
          post_decode: post_decode(),
          options: map(),
          private: map()
        }

  defstruct method: :get,
            url: nil,
            base_url: nil,
            params: [],
            headers: [],
            body: nil,
            before_attempt: nil,
            on_finch_request: nil,
            post_decode: nil,
            options: %{},
            private: %{}

  @doc """
  Builds a new `ReqLLM.HTTP.Request` from a keyword list, map, or existing request.

  Known struct fields are populated on the struct; any additional keys (such as
  `:json`, `:form`, `:form_multipart`, `:auth`, `:receive_timeout`, `:retry`,
  `:max_retries`, `:redirect`, `:compressed`, `:connect_options`, `:adapter`, etc.)
  are merged into `:options`.
  """
  @spec new(keyword() | map() | t()) :: t()
  def new(attrs \\ [])

  def new(%__MODULE__{} = request), do: request

  def new(attrs) when is_list(attrs) do
    attrs |> Map.new() |> new()
  end

  def new(attrs) when is_map(attrs) do
    {struct_fields, extra_options} = Map.split(attrs, @struct_keys)
    base_options = struct_fields |> Map.get(:options, %{}) |> normalize_map()
    merged_options = Map.merge(base_options, extra_options)

    struct_attrs =
      struct_fields
      |> Map.update(:method, :get, &normalize_method/1)
      |> Map.update(:headers, [], &normalize_headers/1)
      |> Map.update(:params, [], &normalize_params/1)
      |> Map.update(:private, %{}, &normalize_map/1)
      |> Map.put(:options, merged_options)

    struct!(__MODULE__, struct_attrs)
  end

  @doc """
  Resolves `base_url`, `url`, and `params` into a `%URI{}`.

  Relative `url` values preserve any path prefix on `base_url` (for example,
  `https://api.example.com/v1` + `"/chat/completions"` becomes
  `https://api.example.com/v1/chat/completions`), while an absolute `url` with a
  scheme overrides `base_url`. Duplicate query keys in `params` are preserved.
  """
  @spec build_uri(t()) :: URI.t()
  def build_uri(%__MODULE__{} = request) do
    url_uri = parse_uri(request.url)

    merged_uri =
      if url_uri.scheme != nil do
        url_uri
      else
        merge_with_base_url(resolve_base_url(request.base_url), url_uri)
      end

    merge_uri_params(merged_uri, request.params)
  end

  @doc false
  @spec struct_keys() :: [atom()]
  def struct_keys, do: @struct_keys

  @doc """
  Builds the full resolved URL string from `base_url`, `url`, and `params`.
  """
  @spec build_url(t()) :: String.t()
  def build_url(%__MODULE__{} = request) do
    request
    |> build_uri()
    |> URI.to_string()
  end

  @doc """
  Formats the HTTP `Host` header value for an IPv6 literal URI, preserving brackets.
  """
  @spec host_header(URI.t()) :: String.t() | nil
  def host_header(%URI{host: host, port: port, scheme: scheme}) when is_binary(host) do
    formatted_host =
      if String.contains?(host, ":") do
        "[#{host}]"
      else
        host
      end

    if is_nil(port) or URI.default_port(scheme) == port do
      formatted_host
    else
      "#{formatted_host}:#{port}"
    end
  end

  def host_header(%URI{}), do: nil

  @doc """
  Returns the first value for header `name` (case-insensitive), or `nil` if absent.
  """
  @spec get_header(t() | headers(), String.t() | atom()) :: String.t() | nil
  def get_header(%__MODULE__{headers: headers}, name) do
    get_header(headers, name)
  end

  def get_header(headers, name) when is_list(headers) do
    target = normalize_header_name(name)

    Enum.find_value(headers, fn {header_name, value} ->
      if normalize_header_name(header_name) == target, do: value
    end)
  end

  @doc false
  @spec get_header_values(headers(), String.t() | atom()) :: [String.t()]
  def get_header_values(headers, name) when is_list(headers) do
    target = normalize_header_name(name)

    for {header_name, value} <- headers,
        normalize_header_name(header_name) == target do
      value
    end
  end

  @doc false
  @spec put_header_in_list(headers(), String.t() | atom(), String.t() | [String.t()] | term()) ::
          headers()
  def put_header_in_list(headers, name, value) when is_list(headers) do
    target = normalize_header_name(name)
    filtered = Enum.reject(headers, &(normalize_header_name(elem(&1, 0)) == target))
    filtered ++ expand_header_entries(target, value)
  end

  @doc false
  @spec delete_header_in_list(headers(), String.t() | atom()) :: headers()
  def delete_header_in_list(headers, name) when is_list(headers) do
    target = normalize_header_name(name)
    Enum.reject(headers, &(normalize_header_name(elem(&1, 0)) == target))
  end

  @doc """
  Sets header `name` to `value` (replacing any existing occurrences case-insensitively).
  """
  @spec put_header(t(), String.t() | atom(), String.t() | [String.t()] | term()) :: t()
  def put_header(%__MODULE__{headers: headers} = request, name, value) do
    %{request | headers: put_header_in_list(headers, name, value)}
  end

  @doc """
  Sets header `name` to `value` only if `name` is not already present (case-insensitive).
  """
  @spec put_new_header(t(), String.t() | atom(), String.t() | term()) :: t()
  def put_new_header(%__MODULE__{} = request, name, value) do
    case get_header(request, name) do
      nil -> put_header(request, name, value)
      _existing -> request
    end
  end

  @doc """
  Deletes all occurrences of header `name` (case-insensitive).
  """
  @spec delete_header(t(), String.t() | atom()) :: t()
  def delete_header(%__MODULE__{headers: headers} = request, name) do
    %{request | headers: delete_header_in_list(headers, name)}
  end

  @doc """
  Sets multiple headers on `request`, normalizing header names to lowercase.
  """
  @spec put_headers(t(), Enumerable.t()) :: t()
  def put_headers(%__MODULE__{} = request, headers) do
    Enum.reduce(headers, request, fn {name, value}, acc ->
      put_header(acc, name, value)
    end)
  end

  @doc """
  Gets a private key from `request.private`, returning `default` when absent.
  """
  @spec get_private(t(), atom(), term()) :: term()
  def get_private(%__MODULE__{private: private}, key, default \\ nil) when is_atom(key) do
    Map.get(private, key, default)
  end

  @doc """
  Stores a private `value` under `key` in `request.private`.
  """
  @spec put_private(t(), atom(), term()) :: t()
  def put_private(%__MODULE__{private: private} = request, key, value) when is_atom(key) do
    %{request | private: Map.put(private, key, value)}
  end

  @doc """
  Merges `opts` (keyword list or map) into `request.options`.
  """
  @spec merge_options(t(), keyword() | map()) :: t()
  def merge_options(%__MODULE__{options: options} = request, opts)
      when is_list(opts) or is_map(opts) do
    %{request | options: Map.merge(options, Map.new(opts))}
  end

  @doc """
  Gets an option from `request.options`, returning `default` when absent.
  """
  @spec get_option(t(), atom(), term()) :: term()
  def get_option(%__MODULE__{options: options}, key, default \\ nil) when is_atom(key) do
    Map.get(options, key, default)
  end

  @doc """
  Fetches an option from `request.options`.
  """
  @spec fetch_option(t(), atom()) :: {:ok, term()} | :error
  def fetch_option(%__MODULE__{options: options}, key) when is_atom(key) do
    Map.fetch(options, key)
  end

  @doc """
  Sets `key` to `value` in `request.options`.
  """
  @spec put_option(t(), atom(), term()) :: t()
  def put_option(%__MODULE__{options: options} = request, key, value) when is_atom(key) do
    %{request | options: Map.put(options, key, value)}
  end

  @doc """
  Drops `keys` from `request.options`.
  """
  @spec drop_options(t(), [atom()]) :: t()
  def drop_options(%__MODULE__{options: options} = request, keys) when is_list(keys) do
    %{request | options: Map.drop(options, keys)}
  end

  @doc """
  Appends a `before_attempt` hook function (or list of functions) to `request`.
  """
  @spec append_before_attempt(t(), before_attempt()) :: t()
  def append_before_attempt(%__MODULE__{} = request, nil), do: request

  def append_before_attempt(%__MODULE__{before_attempt: existing} = request, hook) do
    hooks = List.wrap(existing) ++ List.wrap(hook)
    %{request | before_attempt: hooks}
  end

  @doc """
  Appends a `post_decode` hook function (or list of functions) to `request`.
  """
  @spec append_post_decode(t(), post_decode()) :: t()
  def append_post_decode(%__MODULE__{} = request, nil), do: request

  def append_post_decode(%__MODULE__{post_decode: existing} = request, hook) do
    hooks = List.wrap(existing) ++ List.wrap(hook)
    %{request | post_decode: hooks}
  end

  @doc """
  Runs all `before_attempt` hooks on `request` in order.
  """
  @spec run_before_attempt(t()) :: {:ok, t()} | {:error, term()}
  def run_before_attempt(%__MODULE__{before_attempt: nil} = request), do: {:ok, request}
  def run_before_attempt(%__MODULE__{before_attempt: []} = request), do: {:ok, request}

  def run_before_attempt(%__MODULE__{before_attempt: hook} = request) when is_function(hook, 1) do
    invoke_before_attempt(hook, request)
  end

  def run_before_attempt(%__MODULE__{before_attempt: hooks} = request) when is_list(hooks) do
    Enum.reduce_while(hooks, {:ok, request}, fn hook, {:ok, acc_req} ->
      case invoke_before_attempt(hook, acc_req) do
        {:ok, next_req} -> {:cont, {:ok, next_req}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Runs all `post_decode` hooks for `request` against `response` in order.
  """
  @spec run_post_decode(t(), Response.t()) :: {:ok, Response.t()} | {:error, term()}
  def run_post_decode(%__MODULE__{post_decode: nil}, %Response{} = response),
    do: {:ok, response}

  def run_post_decode(%__MODULE__{post_decode: []}, %Response{} = response),
    do: {:ok, response}

  def run_post_decode(%__MODULE__{post_decode: hook}, %Response{} = response)
      when is_function(hook, 1) do
    invoke_post_decode(hook, response)
  end

  def run_post_decode(%__MODULE__{post_decode: hooks}, %Response{} = response)
      when is_list(hooks) do
    Enum.reduce_while(hooks, {:ok, response}, fn hook, {:ok, acc_resp} ->
      case invoke_post_decode(hook, acc_resp) do
        {:ok, next_resp} -> {:cont, {:ok, next_resp}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp invoke_before_attempt(hook, %__MODULE__{} = request) when is_function(hook, 1) do
    case hook.(request) do
      %__MODULE__{} = updated -> {:ok, updated}
      {:ok, %__MODULE__{} = updated} -> {:ok, updated}
      {:error, _reason} = error -> error
    end
  end

  defp invoke_post_decode(hook, %Response{} = response) when is_function(hook, 1) do
    case hook.(response) do
      %Response{} = updated -> {:ok, updated}
      {:ok, %Response{} = updated} -> {:ok, updated}
      {:error, _reason} = error -> error
      exception when is_exception(exception) -> {:error, exception}
    end
  end

  defp normalize_method(method) when is_atom(method), do: method

  defp normalize_method(method) when is_binary(method) do
    Map.get(@standard_methods, String.downcase(method, :ascii), method)
  end

  defp normalize_map(nil), do: %{}
  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(list) when is_list(list), do: Map.new(list)

  defp normalize_params(nil), do: []
  defp normalize_params(params) when is_list(params), do: params
  defp normalize_params(params) when is_map(params), do: Enum.to_list(params)

  @doc false
  @spec normalize_headers(term()) :: headers()
  def normalize_headers(nil), do: []
  def normalize_headers([]), do: []

  def normalize_headers(headers) when is_map(headers) do
    Enum.flat_map(headers, fn {name, value} ->
      expand_header_entries(normalize_header_name(name), value)
    end)
  end

  def normalize_headers(headers) when is_list(headers) do
    Enum.flat_map(headers, fn
      {name, value} -> expand_header_entries(normalize_header_name(name), value)
      _other -> []
    end)
  end

  def normalize_headers(_other), do: []

  @doc false
  @spec normalize_header_name(term()) :: String.t()
  def normalize_header_name(name) when is_atom(name) do
    name
    |> Atom.to_string()
    |> String.replace("_", "-")
    |> String.downcase(:ascii)
  end

  def normalize_header_name(name) when is_binary(name) do
    String.downcase(name, :ascii)
  end

  def normalize_header_name(name), do: name |> to_string() |> String.downcase(:ascii)

  defp expand_header_entries(name, values) when is_list(values) do
    Enum.map(values, &{name, to_string(&1)})
  end

  defp expand_header_entries(name, value) do
    [{name, to_string(value)}]
  end

  defp resolve_base_url(nil), do: nil
  defp resolve_base_url(fun) when is_function(fun, 0), do: fun.()
  defp resolve_base_url(base_url), do: base_url

  defp parse_uri(nil), do: %URI{}
  defp parse_uri(%URI{} = uri), do: uri
  defp parse_uri(url) when is_binary(url), do: URI.parse(url)

  defp merge_with_base_url(nil, url_uri), do: url_uri

  defp merge_with_base_url(base_url, url_uri) do
    base_uri = parse_uri(base_url)

    %{
      base_uri
      | path: join_paths(base_uri.path, url_uri.path),
        query: merge_raw_queries(base_uri.query, url_uri.query),
        fragment: url_uri.fragment || base_uri.fragment
    }
  end

  defp join_paths(base_path, nil), do: base_path
  defp join_paths(base_path, ""), do: base_path

  defp join_paths(base_path, url_path) when base_path in [nil, ""] do
    if String.starts_with?(url_path, "/"), do: url_path, else: "/" <> url_path
  end

  defp join_paths(base_path, url_path) do
    trimmed_base = String.trim_trailing(base_path, "/")
    trimmed_url = String.trim_leading(url_path, "/")

    case {trimmed_base, trimmed_url} do
      {"", ""} -> "/"
      {"", rest} -> "/" <> rest
      {base, ""} -> base <> "/"
      {base, rest} -> base <> "/" <> rest
    end
  end

  defp merge_raw_queries(nil, url_query), do: url_query
  defp merge_raw_queries("", url_query), do: url_query
  defp merge_raw_queries(base_query, nil), do: base_query
  defp merge_raw_queries(base_query, ""), do: base_query

  defp merge_raw_queries(base_query, url_query) do
    new_params = URI.query_decoder(url_query) |> Enum.to_list()
    encode_merged_query(base_query, new_params)
  end

  defp merge_uri_params(uri, []), do: normalize_empty_query(uri)
  defp merge_uri_params(uri, params) when params == %{}, do: normalize_empty_query(uri)

  defp merge_uri_params(uri, params) do
    new_params = Enum.map(params, fn {name, value} -> {to_string(name), value} end)
    merged_query = encode_merged_query(uri.query || "", new_params)
    normalize_empty_query(%{uri | query: merged_query})
  end

  defp encode_merged_query(existing_query, new_params) do
    old_params = existing_query |> URI.query_decoder() |> Enum.to_list()
    URI.encode_query(old_params ++ new_params)
  end

  defp normalize_empty_query(%URI{query: ""} = uri), do: %{uri | query: nil}
  defp normalize_empty_query(%URI{} = uri), do: uri
end

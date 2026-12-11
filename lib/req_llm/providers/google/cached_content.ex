defmodule ReqLLM.Providers.Google.CachedContent do
  @moduledoc """
  Shared functionality for Google's Context Caching API.

  Both Google AI Studio and Vertex AI support explicit context caching
  through the CachedContent API **for Gemini models only**. Claude models
  on Vertex AI do not support context caching. This module provides shared
  logic for creating and managing cached content.

  ## HTTP Options

  Every function in this module accepts the following options in addition to
  the ones listed in its documentation:

  - `:base_url` - Override the API base URL (e.g. for proxies or test servers).
    For Google AI Studio the default is `"https://generativelanguage.googleapis.com/v1beta"`.
    For Vertex AI the default is `"https://{region}-aiplatform.googleapis.com/v1"` for
    `create/1` and `list/1`, and `"https://aiplatform.googleapis.com/v1"` for the
    name-based operations (`get/1`, `update/1`, `delete/1`), whose `:name` is a full
    resource path.
  - `:receive_timeout` - Timeout for receiving the response in milliseconds
    (defaults to `120_000`).
  - `:google_auth_header` - Send the Google AI Studio API key in the
    `x-goog-api-key` header (defaults to `true`). Set to `false` to use the
    `key` query parameter. This option does not affect Vertex AI authentication.
  - `:http_options` - Keyword list of `ReqLLM.HTTP.Client` options merged into the
    underlying request (e.g. `finch: MyFinch`, `retry: false`, or
    `adapter: {ReqLLM.HTTP.Test, MyStub}` for testing). Requests run through
    ReqLLM's Finch pool (`ReqLLM.Finch`) unless a `:finch` option is given.
  """

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.HTTP.Operation
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Providers.GoogleVertex.Auth, as: VertexAuth

  @google_ai_studio_base_url "https://generativelanguage.googleapis.com/v1beta"
  @vertex_global_base_url "https://aiplatform.googleapis.com/v1"
  @default_receive_timeout 120_000
  @global_region_error "Context caching does not support 'global' region. " <>
                         "Please specify a specific region like 'us-central1', " <>
                         "'us-east1', or 'europe-west1'."

  @type cache_info :: %{
          name: String.t() | nil,
          create_time: String.t() | nil,
          update_time: String.t() | nil,
          expire_time: String.t() | nil,
          usage_metadata: map() | nil,
          model: String.t() | nil,
          display_name: String.t() | nil
        }

  @doc """
  Creates a new cached content resource.

  ## Options

  - `:provider` - Either `:google` (AI Studio) or `:google_vertex` (Vertex AI)
  - `:model` - Model identifier (e.g., "gemini-2.5-flash")
  - `:api_key` - API key (for Google AI Studio)
  - `:service_account_json` - Service account JSON path (for Vertex AI)
  - `:project_id` - GCP project ID (for Vertex AI)
  - `:region` - GCP region (for Vertex AI, defaults to "us-central1")
  - `:contents` - List of content to cache (messages format)
  - `:system_instruction` - Optional system instruction to cache
  - `:tools` - Optional tools to cache
  - `:tool_config` - Optional tool configuration
  - `:ttl` - Time-to-live duration (e.g., "3600s", defaults to "3600s")
  - `:display_name` - Optional display name for the cache
  - `:base_url` - Optional API base URL override
  - `:receive_timeout` - Optional response timeout in milliseconds (defaults to 120000)
  - `:http_options` - Optional `ReqLLM.HTTP.Client` options for the underlying request
  """
  @spec create(keyword()) :: {:ok, cache_info()} | {:error, term()}
  def create(opts) do
    case Keyword.fetch!(opts, :provider) do
      :google ->
        model = Keyword.fetch!(opts, :model)
        contents = Keyword.fetch!(opts, :contents)

        spec = [
          default_base_url: @google_ai_studio_base_url,
          path: "/cachedContents",
          json: build_create_body("models/#{model}", contents, opts)
        ]

        execute_request(:google, :create, :post, spec, opts)

      :google_vertex ->
        _service_account_json = Keyword.fetch!(opts, :service_account_json)
        project_id = Keyword.fetch!(opts, :project_id)
        model = Keyword.fetch!(opts, :model)
        contents = Keyword.fetch!(opts, :contents)
        region = Keyword.get(opts, :region, "us-central1")

        case validate_vertex_region(region) do
          :ok ->
            full_model =
              "projects/#{project_id}/locations/#{region}/publishers/google/models/#{model}"

            spec = [
              default_base_url: vertex_regional_base_url(region),
              path: "/projects/#{project_id}/locations/#{region}/cachedContents",
              json: build_create_body(full_model, contents, opts)
            ]

            execute_request(:google_vertex, :create, :post, spec, opts)

          {:error, _reason} = error ->
            error
        end

      :google_vertex_anthropic ->
        {:error, "Context caching is only supported for Gemini models on Vertex AI"}

      other ->
        {:error, "Unsupported provider for context caching: #{inspect(other)}"}
    end
  end

  @doc """
  Lists all cached content resources.
  """
  @spec list(keyword()) :: {:ok, map()} | {:error, term()}
  def list(opts) do
    params =
      []
      |> maybe_put(:pageSize, Keyword.get(opts, :page_size))
      |> maybe_put(:pageToken, Keyword.get(opts, :page_token))

    case Keyword.fetch!(opts, :provider) do
      :google ->
        spec = [
          default_base_url: @google_ai_studio_base_url,
          path: "/cachedContents",
          params: params
        ]

        execute_request(:google, :list, :get, spec, opts)

      :google_vertex ->
        _service_account_json = Keyword.fetch!(opts, :service_account_json)
        project_id = Keyword.fetch!(opts, :project_id)
        region = Keyword.get(opts, :region, "us-central1")

        case validate_vertex_region(region) do
          :ok ->
            spec = [
              default_base_url: vertex_regional_base_url(region),
              path: "/projects/#{project_id}/locations/#{region}/cachedContents",
              params: params
            ]

            execute_request(:google_vertex, :list, :get, spec, opts)

          {:error, _reason} = error ->
            error
        end

      other ->
        {:error, "Unsupported provider: #{inspect(other)}"}
    end
  end

  @doc """
  Gets details about a specific cached content resource.
  """
  @spec get(keyword()) :: {:ok, cache_info()} | {:error, term()}
  def get(opts) do
    dispatch_named_operation(:get, :get, [], opts)
  end

  @doc """
  Updates the TTL of an existing cached content resource.
  """
  @spec update(keyword()) :: {:ok, cache_info()} | {:error, term()}
  def update(opts) do
    dispatch_named_operation(:update, :patch, [update_body?: true], opts)
  end

  @doc """
  Deletes a cached content resource.
  """
  @spec delete(keyword()) :: :ok | {:error, term()}
  def delete(opts) do
    dispatch_named_operation(:delete, :delete, [], opts)
  end

  defp dispatch_named_operation(action, method, extra, opts) do
    case Keyword.fetch!(opts, :provider) do
      provider when provider in [:google, :google_vertex] ->
        :ok = validate_named_provider_opts(provider, opts)
        name = Keyword.fetch!(opts, :name)

        spec =
          [
            default_base_url: default_named_base_url(provider),
            path: "/#{name}"
          ] ++ named_operation_payload(extra, opts)

        execute_request(provider, action, method, spec, opts)

      other ->
        {:error, "Unsupported provider: #{inspect(other)}"}
    end
  end

  defp validate_named_provider_opts(:google_vertex, opts) do
    case Keyword.fetch(opts, :service_account_json) do
      {:ok, _service_account_json} -> :ok
      :error -> raise KeyError, key: :service_account_json, term: opts
    end
  end

  defp validate_named_provider_opts(:google, _opts), do: :ok

  defp default_named_base_url(:google), do: @google_ai_studio_base_url
  defp default_named_base_url(:google_vertex), do: @vertex_global_base_url

  defp named_operation_payload([update_body?: true], opts) do
    ttl = Keyword.fetch!(opts, :ttl)
    [json: %{ttl: ttl}, params: [updateMask: "ttl"]]
  end

  defp named_operation_payload(_extra, _opts), do: []

  defp execute_request(provider, action, method, spec, opts) do
    with {:ok, extra_http_opts} <- Operation.fetch_http_options(opts),
         {:ok, auth_opts} <- resolve_auth(provider, opts) do
      receive_timeout = Keyword.get(opts, :receive_timeout, @default_receive_timeout)
      headers = Keyword.get(spec, :headers, []) ++ Keyword.get(auth_opts, :headers, [])
      params = Keyword.get(spec, :params, []) ++ Keyword.get(auth_opts, :params, [])
      default_retry = if method == :get, do: :safe_transient, else: false

      [
        method: method,
        base_url: Keyword.get(opts, :base_url, Keyword.fetch!(spec, :default_base_url)),
        url: Keyword.fetch!(spec, :path),
        headers: headers,
        params: params,
        retry: default_retry,
        receive_timeout: receive_timeout
      ]
      |> maybe_put(:json, Keyword.get(spec, :json))
      |> Operation.build_request()
      |> Operation.execute(
        [
          http_options: extra_http_opts,
          opts: opts,
          on_transport_error: &"Request failed: #{inspect(&1)}"
        ],
        &handle_response(&1, action)
      )
    end
  end

  defp resolve_auth(:google, opts) do
    api_key = Keyword.fetch!(opts, :api_key)

    if Keyword.get(opts, :google_auth_header, true) do
      {:ok, headers: [{"x-goog-api-key", api_key}]}
    else
      {:ok, params: [key: api_key]}
    end
  end

  defp resolve_auth(:google_vertex, opts) do
    service_account_json = Keyword.fetch!(opts, :service_account_json)

    case VertexAuth.get_access_token(service_account_json) do
      {:ok, access_token} -> {:ok, headers: [{"authorization", "Bearer #{access_token}"}]}
      {:error, _reason} = error -> error
    end
  end

  defp handle_response(%Response{status: 200}, :delete), do: :ok
  defp handle_response(%Response{status: 200, body: body}, :list), do: {:ok, body}

  defp handle_response(%Response{status: 200, body: body}, _action) do
    {:ok, parse_cache_response(body)}
  end

  defp handle_response(%Response{status: status, body: body}, action) do
    {:error, "Failed to #{action} cached content (status #{status}): #{inspect(body)}"}
  end

  defp validate_vertex_region("global"), do: {:error, @global_region_error}
  defp validate_vertex_region(_region), do: :ok

  defp vertex_regional_base_url(region), do: "https://#{region}-aiplatform.googleapis.com/v1"

  defp build_create_body(model_path, contents, opts) do
    system_instruction = opts |> Keyword.get(:system_instruction) |> format_system_instruction()

    %{
      model: model_path,
      contents: contents,
      ttl: Keyword.get(opts, :ttl, "3600s")
    }
    |> maybe_put(:systemInstruction, system_instruction)
    |> maybe_put(:tools, Keyword.get(opts, :tools))
    |> maybe_put(:toolConfig, Keyword.get(opts, :tool_config))
    |> maybe_put(:displayName, Keyword.get(opts, :display_name))
  end

  defp format_system_instruction(nil), do: nil
  defp format_system_instruction(text) when is_binary(text), do: %{parts: [%{text: text}]}
  defp format_system_instruction(instruction) when is_map(instruction), do: instruction

  defp parse_cache_response(response) when is_map(response) do
    %{
      name: Map.get(response, "name"),
      create_time: Map.get(response, "createTime"),
      update_time: Map.get(response, "updateTime"),
      expire_time: Map.get(response, "expireTime"),
      usage_metadata: Map.get(response, "usageMetadata"),
      model: Map.get(response, "model"),
      display_name: Map.get(response, "displayName")
    }
  end
end

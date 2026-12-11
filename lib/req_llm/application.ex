defmodule ReqLLM.Application do
  @moduledoc false

  @default_http_pool_protocols [:http1]
  @default_http_pool_size 32
  @default_http_pool_count 1

  # Application supervisor for ReqLLM.
  #
  # Starts and supervises the Finch instance used for all buffered and streaming
  # HTTP operations, providing unified connection pools with sensible defaults
  # that can be overridden via application configuration.
  #
  # ## Configuration
  #
  # - `:load_dotenv` - Whether to automatically load `.env` files from the current
  #   working directory at startup. Defaults to `true` when Mix is available and
  #   `false` in releases; an explicit `true` or `false` overrides this default.
  #
  #       config :req_llm, load_dotenv: false

  use Application

  @impl true
  def start(_type, _args) do
    req_llm_load_dotenv = Application.get_env(:req_llm, :load_dotenv, Code.ensure_loaded?(Mix))

    if req_llm_load_dotenv do
      load_dotenv()
    end

    initialize_registry()
    initialize_schema_cache()

    finch_config = get_finch_config()

    children =
      [
        {Finch, finch_config},
        {Task.Supervisor, name: ReqLLM.TaskSupervisor},
        ReqLLM.Providers.GoogleVertex.TokenCache
      ] ++ open_telemetry_children() ++ dev_children()

    opts = [strategy: :one_for_one, name: ReqLLM.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @doc """
  Gets the Finch configuration from application environment with unified pool defaults.

  ReqLLM normalizes all providers through a single connection pool, making it as easy
  as changing the model spec to switch providers.

  Users can override pool configurations by setting:

      config :req_llm,
        http_pool_protocols: [:http1],
        http_pool_size: 32,
        http_pool_count: 1

  Legacy `:stream_pool_protocols`, `:stream_pool_size`, and `:stream_pool_count`
  keys remain supported as fallbacks when the corresponding `:http_pool_*` key is unset.

  Advanced users can replace the full Finch configuration by setting:

      config :req_llm,
        finch: [
          name: ReqLLM.Finch,
          pools: %{
            :default => [protocols: [:http2], size: 1, count: 16]
          }
        ]
  """
  @spec get_finch_config() :: keyword()
  def get_finch_config do
    user_config =
      case Application.get_env(:req_llm, :finch, []) do
        config when is_list(config) -> config
        _other -> []
      end

    default_config =
      if Keyword.keyword?(user_config) and Keyword.has_key?(user_config, :pools) do
        [name: ReqLLM.Finch]
      else
        [name: ReqLLM.Finch, pools: get_default_pools()]
      end

    if Keyword.keyword?(user_config) do
      Keyword.merge(default_config, user_config)
    else
      default_config
    end
  end

  @doc """
  Gets the default Finch name used by ReqLLM for all HTTP operations.
  """
  @spec finch_name() :: atom()
  def finch_name do
    case Application.get_env(:req_llm, :finch, []) do
      config when is_list(config) -> Keyword.get(config, :name, ReqLLM.Finch)
      _other -> ReqLLM.Finch
    end
  end

  defp get_default_pools do
    %{
      :default => [
        protocols: http_pool_protocols(),
        size: http_pool_size(),
        count: http_pool_count()
      ]
    }
  end

  defp http_pool_protocols do
    case fetch_pool_env(:http_pool_protocols, :stream_pool_protocols) do
      {:ok, key, protocols} -> validate_protocols!(protocols, key)
      :error -> @default_http_pool_protocols
    end
  end

  defp http_pool_size do
    case fetch_pool_env(:http_pool_size, :stream_pool_size) do
      {:ok, key, size} -> validate_positive_integer!(size, key)
      :error -> @default_http_pool_size
    end
  end

  defp http_pool_count do
    case fetch_pool_env(:http_pool_count, :stream_pool_count) do
      {:ok, key, count} -> validate_positive_integer!(count, key)
      :error -> @default_http_pool_count
    end
  end

  defp fetch_pool_env(primary_key, legacy_key) do
    case Application.fetch_env(:req_llm, primary_key) do
      {:ok, value} ->
        {:ok, primary_key, value}

      :error ->
        case Application.fetch_env(:req_llm, legacy_key) do
          {:ok, value} -> {:ok, legacy_key, value}
          :error -> :error
        end
    end
  end

  defp validate_positive_integer!(value, _key) when is_integer(value) and value > 0, do: value

  defp validate_positive_integer!(value, key) do
    raise ReqLLM.Error.Invalid.Parameter.exception(
            parameter: "#{key} must be a positive integer, got: #{inspect(value)}"
          )
  end

  defp validate_protocols!(protocols, key)
       when is_list(protocols) and protocols != [] do
    if Enum.all?(protocols, &(&1 in [:http1, :http2])) do
      protocols
    else
      invalid_protocols!(protocols, key)
    end
  end

  defp validate_protocols!(protocols, key), do: invalid_protocols!(protocols, key)

  defp invalid_protocols!(protocols, key) do
    message =
      "#{key} must be a non-empty list containing :http1 and/or :http2, " <>
        "got: #{inspect(protocols)}"

    raise ReqLLM.Error.Invalid.Parameter.exception(parameter: message)
  end

  if Code.ensure_loaded?(Mix) and Mix.env() == :dev do
    defp dev_children do
      if System.get_env("TIDEWAVE_REPL") == "true" and Code.ensure_loaded?(Tidewave) and
           Code.ensure_loaded?(Bandit) do
        ensure_tidewave_started()
        port = String.to_integer(System.get_env("TIDEWAVE_PORT", "10001"))
        [{Bandit, plug: Tidewave, port: port}]
      else
        []
      end
    end

    defp ensure_tidewave_started do
      case Application.ensure_all_started(:tidewave) do
        {:ok, _} -> :ok
        {:error, _} -> :ok
      end
    end
  else
    defp dev_children, do: []
  end

  defp open_telemetry_children do
    if open_telemetry_storage_enabled?() do
      [ReqLLM.OpenTelemetry.Storage]
    else
      []
    end
  end

  defp open_telemetry_storage_enabled? do
    case Application.fetch_env(:req_llm, :open_telemetry_storage) do
      {:ok, enabled?} when is_boolean(enabled?) -> enabled?
      _other -> Code.ensure_loaded?(:otel_tracer)
    end
  end

  defp initialize_registry do
    ReqLLM.Providers.initialize()
  end

  defp initialize_schema_cache do
    :ets.new(:req_llm_schema_cache, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])
  end

  if Code.ensure_loaded?(Dotenvy) do
    defp load_dotenv do
      env_file = Path.join(File.cwd!(), ".env")

      if File.exists?(env_file) do
        case Dotenvy.source(env_file) do
          {:ok, env_map} ->
            Enum.each(env_map, fn {key, value} ->
              if System.get_env(key) == nil do
                System.put_env(key, value)
              end
            end)

          {:error, _reason} ->
            :ok
        end
      else
        :ok
      end
    end
  else
    defp load_dotenv, do: :ok
  end
end

defmodule ReqLLM.Providers do
  @moduledoc """
  Provider discovery and dispatch via introspection.

  Automatically discovers all modules implementing ReqLLM.Provider
  behaviour at startup and stores provider_id → module mapping.

  External packages can register custom providers via `register/1`:

      defmodule MyApp.Application do
        def start(_type, _args) do
          ReqLLM.Providers.register(MyApp.CustomProvider)
          # ...
        end
      end
  """

  alias ReqLLM.Provider.Registry

  @spec initialize() :: :ok | :aborted
  def initialize do
    providers = discover_providers()

    registry =
      for module <- providers,
          {:ok, provider_id} <- [get_provider_id(module)],
          into: %{} do
        {provider_id, module}
      end

    configured =
      :req_llm
      |> Application.get_env(:custom_providers, [])
      |> Enum.flat_map(fn module ->
        case validate_provider_module(module) do
          {:ok, id} -> [{id, module}]
          {:error, _error} -> []
        end
      end)
      |> Map.new()

    mutate_registry(fn current ->
      registry |> Map.merge(current) |> Map.merge(configured)
    end)
  end

  @doc "Returns `{:ok, module}` for a registered provider ID or `{:error, error}` for an unknown ID."
  defdelegate get(provider_id), to: Registry

  @doc "Returns the provider module or raises an exception if the ID is unknown."
  defdelegate get!(provider_id), to: Registry

  @doc "Lists the registered provider IDs in sorted order."
  defdelegate list(), to: Registry

  @spec register(module()) :: {:ok, atom()} | {:error, Exception.t()} | :error | :aborted
  def register(module) when is_atom(module) do
    with {:ok, provider_id} <- validate_provider_module(module),
         :ok <- update_registry(provider_id, module) do
      {:ok, provider_id}
    end
  end

  @spec register!(module()) :: atom()
  def register!(module) do
    case register(module) do
      {:ok, provider_id} -> provider_id
      {:error, error} -> raise error
    end
  end

  @spec unregister(atom()) :: :ok | :aborted
  def unregister(provider_id) when is_atom(provider_id) do
    mutate_registry(&Map.delete(&1, provider_id))
  end

  @spec get_env_key(atom()) :: String.t() | nil
  def get_env_key(provider_id) do
    case get(provider_id) do
      {:ok, module} ->
        if function_exported?(module, :default_env_key, 0) do
          module.default_env_key()
        end

      _ ->
        nil
    end
  end

  defp discover_providers do
    {:ok, modules} = :application.get_key(:req_llm, :modules)

    Enum.filter(modules, fn module ->
      try do
        behaviours = module.__info__(:attributes)[:behaviour] || []
        ReqLLM.Provider in behaviours and module != ReqLLM.Providers.CatalogGateway
      rescue
        _ -> false
      end
    end)
  end

  defp get_provider_id(module) do
    if function_exported?(module, :provider_id, 0) do
      {:ok, module.provider_id()}
    else
      module_name =
        module
        |> Atom.to_string()
        |> String.split(".")
        |> List.last()
        |> String.downcase()

      provider_id =
        try do
          String.to_existing_atom(module_name)
        rescue
          ArgumentError -> module
        end

      {:ok, provider_id}
    end
  rescue
    _ -> :error
  end

  defp validate_provider_module(module) do
    behaviours = module.__info__(:attributes)[:behaviour] || []

    if ReqLLM.Provider in behaviours do
      get_provider_id(module)
    else
      {:error,
       ReqLLM.Error.Invalid.Provider.exception(
         message: "Module #{inspect(module)} does not implement ReqLLM.Provider behaviour"
       )}
    end
  rescue
    error ->
      {:error,
       ReqLLM.Error.Invalid.Provider.exception(
         message: "Failed to validate provider module #{inspect(module)}: #{inspect(error)}"
       )}
  end

  defp update_registry(provider_id, module) do
    mutate_registry(&Map.put(&1, provider_id, module))
  end

  defp mutate_registry(update) do
    Registry.update({__MODULE__, :registry}, update)
  end
end

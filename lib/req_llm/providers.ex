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

  @registry_key :req_llm_providers

  def initialize do
    registry =
      for module <- ReqLLM.Provider.Declarations.app_modules(),
          discoverable?(module),
          {:ok, provider_id} <- [get_provider_id(module)],
          into: %{},
          do: {provider_id, module}

    configured =
      :req_llm
      |> Application.get_env(:custom_providers, [])
      |> Map.new(fn module ->
        case validate_provider_module(module) do
          {:ok, id} -> {id, module}
          {:error, error} -> raise error
        end
      end)

    mutate_registry(fn current ->
      registry |> Map.merge(current) |> Map.merge(configured)
    end)
  end

  def get(provider_id) when is_atom(provider_id) do
    case :persistent_term.get(@registry_key, %{}) do
      %{^provider_id => module} -> {:ok, module}
      _ -> {:error, ReqLLM.Error.Invalid.Provider.exception(provider: provider_id)}
    end
  end

  def get!(provider_id) do
    case get(provider_id) do
      {:ok, module} -> module
      {:error, error} -> raise error
    end
  end

  def list do
    :persistent_term.get(@registry_key, %{})
    |> Map.keys()
    |> Enum.sort()
  end

  def register(module) when is_atom(module) do
    with {:ok, provider_id} <- validate_provider_module(module),
         :ok <- update_registry(provider_id, module) do
      {:ok, provider_id}
    end
  end

  def register!(module) do
    case register(module) do
      {:ok, provider_id} -> provider_id
      {:error, error} -> raise error
    end
  end

  def unregister(provider_id) when is_atom(provider_id) do
    mutate_registry(&Map.delete(&1, provider_id))
  end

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

  defp discoverable?(module) do
    module != ReqLLM.Providers.CatalogGateway and provider_module?(module)
  rescue
    _ -> false
  end

  defp provider_module?(module) do
    ReqLLM.Provider in (module.__info__(:attributes)[:behaviour] || [])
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
    if provider_module?(module) do
      with :ok <- ReqLLM.Provider.Contract.validate(module, module.__info__(:functions)) do
        get_provider_id(module)
      end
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
    :global.trans(
      {{__MODULE__, :registry}, self()},
      fn ->
        current = :persistent_term.get(@registry_key, %{})
        :persistent_term.put(@registry_key, update.(current))
        :ok
      end,
      [node()]
    )
  end
end

defmodule ReqLLM.Provider.Declarations do
  @moduledoc false

  @doc """
  Finds the first-party module that states the internal declaration
  `name/arity` for a provider id.

  The index maps each declaring module's provider id to the module. It holds
  only ReqLLM's own modules, so a custom provider registered under a
  first-party id does not change the answer that id gets. The index for each
  declaration is built once and kept in `:persistent_term`.
  """
  @spec first_party(term(), atom(), non_neg_integer()) :: {:ok, module()} | :error
  def first_party(provider_id, name, arity) do
    Map.fetch(index(name, arity).by_id, provider_id)
  end

  @doc """
  Finds the first-party module that states the internal declaration
  `name/arity` for a provider id given as a string, such as the name in a
  model map. The string must equal the provider id's atom name.
  """
  @spec first_party_named(term(), atom(), non_neg_integer()) :: {:ok, module()} | :error
  def first_party_named(provider_name, name, arity) when is_binary(provider_name) do
    Map.fetch(index(name, arity).by_name, provider_name)
  end

  def first_party_named(_provider_name, _name, _arity), do: :error

  @doc """
  Lists the provider ids whose first-party module states the internal
  declaration `name/arity`.
  """
  @spec first_party_ids(atom(), non_neg_integer()) :: [term()]
  def first_party_ids(name, arity), do: Map.keys(index(name, arity).by_id)

  @doc """
  Whether a module is the first-party module that states the internal
  declaration `name/arity` for its provider id.
  """
  @spec first_party_module?(term(), atom(), non_neg_integer()) :: boolean()
  def first_party_module?(module, name, arity) do
    MapSet.member?(index(name, arity).modules, module)
  end

  @doc false
  @spec app_modules(atom()) :: [module()]
  def app_modules(app \\ :req_llm) when is_atom(app) do
    case :application.get_key(app, :modules) do
      {:ok, modules} when is_list(modules) ->
        modules

      :undefined ->
        _ = Application.load(app)

        case :application.get_key(app, :modules) do
          {:ok, modules} when is_list(modules) ->
            modules

          :undefined ->
            raise "unable to load #{inspect(app)} application modules for provider declaration indexing"
        end
    end
  end

  defp index(name, arity) do
    case :persistent_term.get({__MODULE__, name, arity}, nil) do
      nil -> build_index(name, arity)
      entry -> entry
    end
  end

  defp build_index(name, arity) do
    by_id =
      for module <- app_modules(:req_llm),
          declares?(module, name, arity),
          into: %{},
          do: {module.provider_id(), module}

    by_name =
      for {provider_id, module} <- by_id,
          is_atom(provider_id),
          into: %{},
          do: {Atom.to_string(provider_id), module}

    entry = %{by_id: by_id, by_name: by_name, modules: MapSet.new(Map.values(by_id))}
    :persistent_term.put({__MODULE__, name, arity}, entry)
    entry
  end

  defp declares?(module, name, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, name, arity) and
      function_exported?(module, :provider_id, 0)
  end
end

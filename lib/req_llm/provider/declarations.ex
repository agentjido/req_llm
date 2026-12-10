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
    Map.fetch(index(name, arity), provider_id)
  end

  @doc """
  Finds the module registered for a provider id in the live registry when it
  states the internal declaration `name/arity`.
  """
  @spec registered(atom(), atom(), non_neg_integer()) :: {:ok, module()} | :error
  def registered(provider_id, name, arity) when is_atom(provider_id) do
    with {:ok, provider_module} <- ReqLLM.Providers.get(provider_id),
         true <- Code.ensure_loaded?(provider_module),
         true <- function_exported?(provider_module, name, arity) do
      {:ok, provider_module}
    else
      _ -> :error
    end
  end

  defp index(name, arity) do
    case :persistent_term.get({__MODULE__, name, arity}, nil) do
      nil -> build_index(name, arity)
      index -> index
    end
  end

  defp build_index(name, arity) do
    case :application.get_key(:req_llm, :modules) do
      {:ok, modules} ->
        index =
          for module <- modules,
              declares?(module, name, arity),
              into: %{},
              do: {module.provider_id(), module}

        :persistent_term.put({__MODULE__, name, arity}, index)
        index

      :undefined ->
        %{}
    end
  end

  defp declares?(module, name, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, name, arity) and
      function_exported?(module, :provider_id, 0)
  end
end

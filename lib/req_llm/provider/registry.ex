defmodule ReqLLM.Provider.Registry do
  @moduledoc false

  @registry_key :req_llm_providers

  @spec get(atom()) :: {:ok, module()} | {:error, Exception.t()}
  def get(provider_id) when is_atom(provider_id) do
    case :persistent_term.get(@registry_key, %{}) do
      %{^provider_id => module} -> {:ok, module}
      _ -> {:error, ReqLLM.Error.Invalid.Provider.exception(provider: provider_id)}
    end
  end

  @spec get!(atom()) :: module()
  def get!(provider_id) do
    case get(provider_id) do
      {:ok, module} -> module
      {:error, error} -> raise error
    end
  end

  @spec list() :: [atom()]
  def list do
    :persistent_term.get(@registry_key, %{})
    |> Map.keys()
    |> Enum.sort()
  end

  @spec update(term(), (map() -> map())) :: :ok | :aborted
  def update(lock, update) do
    :global.trans(
      {lock, self()},
      fn ->
        current = :persistent_term.get(@registry_key, %{})
        :persistent_term.put(@registry_key, update.(current))
        :ok
      end,
      [node()]
    )
  end
end

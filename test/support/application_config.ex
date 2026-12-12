defmodule ReqLLM.TestSupport.ApplicationConfig do
  @moduledoc """
  Temporary ReqLLM application configuration for synchronous ExUnit tests.

  Snapshots each configured key before setting it and restores its original
  value with `ExUnit.Callbacks.on_exit/1`. Keys that were absent are deleted;
  explicitly configured `nil` values remain present. Use only in tests or setup
  callbacks of cases with `async: false`, since application configuration is global.
  """

  @doc """
  Sets ReqLLM configuration until the current test exits, even if it fails.

      ReqLLM.TestSupport.ApplicationConfig.put_env(
        schema_cache_max_bytes: 1_024,
        schema_cache_eviction_strategy: ReqLLM.Schema.EvictionStrategy.FIFO
      )

  Multiple calls restore their snapshots in reverse order on exit.
  """
  @spec put_env(keyword()) :: :ok
  def put_env(config) do
    restore_on_exit(Keyword.keys(config))
    Enum.each(config, fn {key, value} -> Application.put_env(:req_llm, key, value) end)
  end

  @doc "Removes the selected ReqLLM settings until the test exits."
  @spec isolate!([atom()]) :: :ok
  def isolate!(keys) do
    restore_on_exit(keys)
    Enum.each(keys, &Application.delete_env(:req_llm, &1))
  end

  @doc "Saves the selected settings for restoration without changing the current values."
  @spec restore_on_exit([atom()], atom()) :: :ok
  def restore_on_exit(keys, app \\ :req_llm) do
    previous = Map.new(keys, &{&1, Application.fetch_env(app, &1)})

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(app, key, value)
        {key, :error} -> Application.delete_env(app, key)
      end)
    end)
  end
end

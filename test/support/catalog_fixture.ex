defmodule ReqLLM.Test.CatalogFixture do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1]

  def installed_models? do
    Code.ensure_loaded?(LLMDB) and function_exported?(LLMDB, :loaded_catalog_revision, 0) and
      not function_exported?(LLMDB, :load, 1)
  end

  def install!(app, models) when is_atom(app) do
    models = Enum.map(models, &attributes/1)

    if installed_models?() do
      install_definitions!(app, models)
    else
      custom =
        models
        |> Enum.group_by(& &1.provider)
        |> Map.new(fn {provider, offers} ->
          {provider, [models: Map.new(offers, &{&1.id, Map.drop(&1, [:provider, :id])})]}
        end)

      config = Application.get_env(:llm_db, :custom, %{})
      allow = Application.get_env(:llm_db, :filter, %{})[:allow] || :all

      allow =
        case allow do
          :all ->
            :all

          providers when is_map(providers) ->
            Enum.reduce(custom, providers, fn {provider, _}, acc ->
              Map.put(acc, provider, ["*"])
            end)
        end

      load_legacy!(allow: allow, custom: Map.merge(config, custom))
    end

    :ok
  end

  def load_legacy!(opts) do
    load = Function.capture(LLMDB, :load, 1)
    on_exit(restore_legacy_catalog(load))
    {:ok, _} = load.(opts)
    :ok
  end

  defp restore_legacy_catalog(load) do
    store = LLMDB.Store

    with true <- Code.ensure_loaded?(store),
         true <- function_exported?(store, :get, 0),
         true <- function_exported?(store, :put!, 2),
         %{snapshot: snapshot, opts: opts} when is_map(snapshot) and is_list(opts) <-
           Function.capture(store, :get, 0).() do
      put = Function.capture(store, :put!, 2)
      fn -> :ok = put.(snapshot, opts) end
    else
      _ -> fn -> {:ok, _} = load.([]) end
    end
  end

  defp attributes(%LLMDB.Model{} = model) do
    model |> Map.from_struct() |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp attributes(model), do: model

  defp install_definitions!(app, models) do
    original = Application.fetch_env(:llm_db, :installed_models)
    root = Path.join(System.tmp_dir!(), "req-llm-catalog-#{System.unique_integer([:positive])}")
    app_dir = Path.join(root, Atom.to_string(app))
    ebin = Path.join(app_dir, "ebin")
    directory = Path.join(app_dir, "priv/llm_db/models")

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:llm_db, :installed_models, value)
        :error -> Application.delete_env(:llm_db, :installed_models)
      end

      :code.del_path(String.to_charlist(ebin))
      File.rm_rf!(root)
    end)

    File.mkdir_p!(ebin)
    File.mkdir_p!(directory)

    for {model, index} <- Enum.with_index(models) do
      definition = %{
        "$schema" => "https://llmcatalog.dev/schemas/model/v1.json",
        "schema_version" => 1,
        "snapshot_id" => String.duplicate("0", 64),
        "model" => model
      }

      File.write!(Path.join(directory, "#{index}.json"), Jason.encode!(definition))
    end

    true = :code.add_patha(String.to_charlist(ebin))
    Application.put_env(:llm_db, :installed_models, app)
  end
end

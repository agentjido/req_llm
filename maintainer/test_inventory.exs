defmodule ReqLLM.TestInventory do
  @moduledoc """
  ExUnit formatter for comparing offline runs. Set TEST_INVENTORY to an output file.
  Line numbers and timings can change when a test moves.
  """
  use GenServer

  @tags ~w(contract host_contract suspected_defect coverage integration provider model scenario operation mode)a

  @impl true
  def init(_opts), do: {:ok, {System.fetch_env!("TEST_INVENTORY"), []}}

  @impl true
  def handle_cast({:test_finished, test}, {path, rows}) do
    status = if test.state, do: elem(test.state, 0), else: :passed
    tags = for key <- @tags, Map.has_key?(test.tags, key), do: {key, test.tags[key]}
    fields = [Path.relative_to_cwd(test.tags.file), test.module, test.name, status, tags]
    row = Enum.map_join(fields, "\t", &inspect(&1, limit: :infinity, printable_limit: :infinity))
    {:noreply, {path, [row | rows]}}
  end

  def handle_cast({:suite_finished, _times}, {path, rows} = state) do
    File.write!(path, Enum.map(Enum.sort(rows), &[&1, "\n"]))
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}
end

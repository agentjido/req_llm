defmodule ReqLLM.Test.TelemetryEvents do
  @moduledoc """
  Serial tests collect events when the caller or stream finishes. A second
  handler checks for late events across tests, using one final wait per module.
  It retains only request IDs and event names.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  def watch(events, window) do
    {:ok, observer} = Agent.start(fn -> {%{}, %{}} end, name: __MODULE__)
    handler = make_ref()

    on_exit(fn ->
      Process.sleep(window)
      :telemetry.detach(handler)
      {observed, expected} = Agent.get(observer, & &1)
      Agent.stop(observer)

      for {id, names} <- expected do
        assert observed[id] == names, "Unexpected telemetry for request #{inspect(id)}"
      end
    end)

    :ok = :telemetry.attach_many(handler, events, &__MODULE__.record/4, observer)
  end

  def record(name, _measurements, metadata, observer) do
    id = Map.get(metadata, :request_id)

    Agent.update(observer, fn {seen, expected} ->
      {Map.update(seen, id, [name], &[name | &1]), expected}
    end)
  end

  def complete(events) do
    completed = Enum.group_by(Enum.reverse(events), &Map.get(&1.metadata, :request_id), & &1.name)
    Agent.update(__MODULE__, fn {seen, expected} -> {seen, Map.merge(expected, completed)} end)
    events
  end

  def attach(events), do: attach(events, :all)

  def attach(events, model_id) do
    handler = make_ref()
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.deliver/4, {self(), model_id})
    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  def deliver(name, measurements, metadata, {pid, model_id}) do
    if model_id == :all or match?(%{model: %{id: ^model_id}}, metadata) do
      send(pid, {:telemetry_event, name, measurements, metadata})
    end
  end

  def collect_events(terminals \\ [:stop]) do
    events = drain([])

    actual =
      for %{name: [:req_llm, :request, result]} <- events,
          result in [:stop, :exception],
          do: result

    assert actual == terminals
    complete(events)
  end

  defp drain(acc) do
    receive do
      {:telemetry_event, name, measurements, metadata} ->
        drain([%{name: name, measurements: measurements, metadata: metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end

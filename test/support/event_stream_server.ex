defmodule ReqLLM.Test.EventStreamServer do
  @moduledoc """
  Collects transport events in order. Wait for the task's own monitor and
  result before checking its final events, even when it has already exited.
  """
  use GenServer

  import ExUnit.Assertions

  def start_link, do: GenServer.start_link(__MODULE__, [])
  def events(pid), do: GenServer.call(pid, :events)

  def await(task_pid) do
    assert_receive {:DOWN, ref, :process, ^task_pid, :normal}, 5_000
    assert_received {^ref, result}
    result
  end

  def done(_request, acc, callback) do
    events = [{:status, 200}, {:headers, []}, {:data, "data: [DONE]\n\n"}, :done]
    {:ok, Enum.reduce(events, acc, callback)}
  end

  @impl true
  def init(_), do: {:ok, []}

  @impl true
  def handle_call(:events, _from, state), do: {:reply, Enum.reverse(state), state}
  def handle_call({:http_event, event}, _from, state), do: {:reply, :ok, [event | state]}
end

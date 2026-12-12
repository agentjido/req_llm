defmodule ReqLLM.Streaming.Waiter do
  @moduledoc false

  def new(from, kind, timeout) do
    monitor = Process.monitor(elem(from, 0))

    %{
      from: from,
      timer: waiter_timer(kind, timeout, monitor),
      monitor: monitor
    }
  end

  defp waiter_timer(_kind, :infinity, _monitor), do: nil

  defp waiter_timer(:bedrock, timeout, monitor),
    do: Process.send_after(self(), {:waiter_timeout, monitor, timeout}, timeout)

  defp waiter_timer(kind, timeout, monitor),
    do: Process.send_after(self(), {:waiter_timeout, kind, monitor, timeout}, timeout)

  def dispatch([], queue, message), do: {[], :queue.in(message, queue)}

  def dispatch([waiter | rest], queue, message) do
    cancel(waiter)

    if Process.alive?(elem(waiter.from, 0)) do
      GenServer.reply(waiter.from, {:ok, message})
      {rest, queue}
    else
      dispatch(rest, queue, message)
    end
  end

  def expire(waiting, monitor, kind, timeout) do
    remove_matching(waiting, monitor, fn waiter ->
      reply(waiter, {:error, ReqLLM.Error.API.Timeout.exception(kind: kind, timeout: timeout)})
    end)
  end

  def remove(waiting, monitor), do: remove_matching(waiting, monitor, &cancel/1)

  defp remove_matching(waiting, monitor, finish) do
    {matched, remaining} = Enum.split_with(waiting, &(&1.monitor == monitor))
    Enum.each(matched, finish)
    remaining
  end

  defp cancel(waiter) do
    if waiter.timer, do: Process.cancel_timer(waiter.timer, async: true, info: false)
    Process.demonitor(waiter.monitor, [:flush])
  end

  def reply(waiter, reply) do
    cancel(waiter)
    GenServer.reply(waiter.from, reply)
  end
end

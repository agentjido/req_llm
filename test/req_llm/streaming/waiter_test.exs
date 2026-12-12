defmodule ReqLLM.Streaming.WaiterTest do
  use ExUnit.Case, async: true
  alias ReqLLM.Streaming.Waiter

  test "a caller that dies before dispatch cannot consume a pending event" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    dead = Waiter.new({pid, make_ref()}, :receive, :infinity)
    tag = make_ref()
    live = Waiter.new({self(), tag}, :receive, 10_000)
    queue = :queue.new()

    assert {[], ^queue} = Waiter.dispatch([dead, live], queue, :frame)
    assert_received {^tag, {:ok, :frame}}
    assert [] == Waiter.expire([], live.monitor, :receive, 10_000)
    refute_received {^tag, _}
  end
end

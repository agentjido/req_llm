defmodule ReqLLM.Test.CallTraceTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Test.CallTrace

  defmodule Target do
    def one(x), do: two(x) + 1
    def two(x), do: x * 2
    def boom(_x), do: raise("boom")
  end

  @one {Target, :one, 1}
  @two {Target, :two, 1}
  @boom {Target, :boom, 1}

  setup do
    on_exit(fn ->
      for mfa <- [@one, @two, @boom] do
        :erlang.trace_pattern(mfa, false, [:local])
        :erlang.trace_pattern(mfa, false, [:global])
      end
    end)
  end

  @tag :tmp_dir
  test "loads a target before tracing and restores its original state", %{tmp_dir: tmp_dir} do
    {:module, module, beam, _} =
      defmodule UnloadedTarget do
        def echo(value), do: value
      end

    File.write!(Path.join(tmp_dir, "#{module}.beam"), beam)
    assert Code.prepend_path(tmp_dir)

    on_exit(fn ->
      Code.delete_path(tmp_dir)
      :code.delete(module)
      :code.purge(module)
    end)

    mfa = {module, :echo, 1}
    Code.ensure_loaded!(module)
    assert :code.delete(module)
    :code.purge(module)
    assert :code.is_loaded(module) == false

    assert {:ok, [{^module, :echo, [:ok]}]} = CallTrace.calls([mfa], fn -> module.echo(:ok) end)
    assert :erlang.trace_info(mfa, :traced) == {:traced, false}
    assert tracers() == []
  end

  test "rejects an unknown function before starting a tracer or calling the body" do
    assert_raise ArgumentError, ~r/unknown trace target/, fn ->
      CallTrace.calls([@one, {Target, :missing, 1}], fn -> flunk("called body") end)
    end

    assert :erlang.trace_info(@one, :traced) == {:traced, false}
    assert tracers() == []
  end

  test "records local calls of the caller in order and returns the result" do
    assert {5, calls} = CallTrace.calls([@one, @two], fn -> Target.one(2) end)
    assert calls == [{Target, :one, [2]}, {Target, :two, [2]}]
    assert CallTrace.calls_to(calls, Target, :two) == [[2]]
  end

  test "ignores other processes unless spawned is set" do
    run = fn ->
      task = Task.async(fn -> Target.two(3) end)
      Task.await(task)
    end

    assert {6, []} = CallTrace.calls([@two], run)
    assert {6, [{Target, :two, [3]}]} = CallTrace.calls([@two], run, spawned: true)
    assert :erlang.trace_info(:new_processes, :flags) == {:flags, []}
  end

  test "restores local, match-spec and global patterns set before the call" do
    match_spec = [{:_, [], [{:return_trace}]}]
    :erlang.trace_pattern(@one, match_spec, [:local])
    :erlang.trace_pattern(@two, true, [:global])
    before = patterns([@one, @two, @boom])

    assert {5, _calls} = CallTrace.calls([@one, @two, @boom], fn -> Target.one(2) end)

    assert patterns([@one, @two, @boom]) == before
    assert before == [{:local, match_spec}, {:global, []}, {false, false}]
  end

  test "restores patterns, clears flags and stops its tracer when the function raises" do
    :erlang.trace_pattern(@two, true, [:global])
    before = patterns([@one, @two, @boom])

    assert_raise RuntimeError, "boom", fn ->
      CallTrace.calls([@one, @two, @boom], fn -> Target.boom(1) end, spawned: true)
    end

    assert patterns([@one, @two, @boom]) == before
    assert :erlang.trace_info(self(), :flags) == {:flags, []}
    assert :erlang.trace_info(:new_processes, :flags) == {:flags, []}
    assert tracers() == []
  end

  test "stops its tracer after a successful call" do
    assert {5, _calls} = CallTrace.calls([@one], fn -> Target.one(2) end, spawned: true)
    assert tracers() == []
  end

  test "refuses to replace an existing tracer and changes nothing" do
    other = spawn(fn -> Process.sleep(:infinity) end)
    :erlang.trace(self(), true, [:send, {:tracer, other}])
    before = patterns([@one])

    try do
      assert_raise ArgumentError, ~r/already traced/, fn ->
        CallTrace.calls([@one], fn -> Target.one(2) end)
      end

      assert :erlang.trace_info(self(), :tracer) == {:tracer, other}
      assert patterns([@one]) == before
    after
      :erlang.trace(self(), false, [:all])
      Process.exit(other, :kill)
    end
  end

  defp patterns(mfas) do
    for mfa <- mfas do
      {:traced, traced} = :erlang.trace_info(mfa, :traced)
      {:match_spec, match_spec} = :erlang.trace_info(mfa, :match_spec)
      {traced, match_spec}
    end
  end

  defp tracers do
    for pid <- Process.list(),
        {:current_function, {CallTrace, _function, _arity}} <-
          [Process.info(pid, :current_function)],
        do: pid
  end
end

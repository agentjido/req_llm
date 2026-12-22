defmodule ReqLLM.Test.CallTrace do
  @moduledoc """
  Records calls the current process makes to selected functions.

  `calls/2` enables local call tracing on the given MFAs and on the calling
  process, runs the function, and returns `{result, calls}` with each call as
  `{module, function, args}` in call order. Afterwards it restores the trace
  patterns those MFAs had, so patterns set before the call keep working.

  A process has at most one tracer, so the calling process must not already be
  traced; `calls/2` raises `ArgumentError` instead of replacing its tracer.
  """

  @spec calls([mfa()], (-> result)) :: {result, [{module(), atom(), list()}]} when result: var
  def calls(mfas, fun) do
    ensure_untraced!()
    patterns = Enum.map(mfas, &saved_pattern/1)
    tracer = spawn_link(fn -> collect([]) end)
    Enum.each(mfas, &:erlang.trace_pattern(&1, true, [:local]))
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      result = fun.()
      ref = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _pid, ^ref} -> :ok
      end

      send(tracer, {:dump, self()})

      receive do
        {:calls, calls} -> {result, calls}
      end
    after
      :erlang.trace(self(), false, [:call])
      Enum.each(patterns, &restore_pattern/1)
    end
  end

  @spec calls_to([{module(), atom(), list()}], module(), atom()) :: [list()]
  def calls_to(calls, module, function) do
    for {^module, ^function, args} <- calls, do: args
  end

  defp saved_pattern(mfa) do
    {:traced, traced} = :erlang.trace_info(mfa, :traced)
    {:match_spec, match_spec} = :erlang.trace_info(mfa, :match_spec)
    {mfa, traced, match_spec}
  end

  defp restore_pattern({mfa, traced, match_spec}) do
    :erlang.trace_pattern(mfa, false, [:local])

    case traced do
      false -> :ok
      :local -> :erlang.trace_pattern(mfa, pattern_spec(match_spec), [:local])
      :global -> :erlang.trace_pattern(mfa, pattern_spec(match_spec), [:global])
    end
  end

  defp pattern_spec(match_spec) when match_spec in [false, []], do: true
  defp pattern_spec(match_spec), do: match_spec

  defp ensure_untraced! do
    case :erlang.trace_info(self(), :flags) do
      {:flags, []} ->
        :ok

      {:flags, flags} ->
        raise ArgumentError,
              "the calling process is already traced with #{inspect(flags)}; " <>
                "ReqLLM.Test.CallTrace.calls/2 will not replace its tracer"
    end
  end

  defp collect(acc) do
    receive do
      {:trace, _pid, :call, {module, function, args}} ->
        collect([{module, function, args} | acc])

      {:dump, from} ->
        send(from, {:calls, Enum.reverse(acc)})
    end
  end
end

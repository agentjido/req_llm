defmodule ReqLLM.Test.CallTrace do
  @moduledoc """
  Records calls to selected functions while a function runs.

  `calls/3` enables local call tracing on the given MFAs, runs the function and
  returns `{result, calls}` with each call as `{module, function, args}` in the
  order the tracer received them. By default it traces only the calling process.
  With `spawned: true` it also traces every process created while the function
  runs, such as a stream server started for the call.

  Trace patterns and the `:new_processes` flag are VM-wide, so use it only in
  `async: false` test modules. Afterwards it restores the trace pattern each MFA
  had, turns off the flags it set and stops its tracer, also when the function
  raises, exits or throws. It raises `ArgumentError` instead of replacing a
  tracer that the calling process, or new processes, already have.
  """

  @type call :: {module(), atom(), list()}

  @spec calls([mfa()], (-> result), keyword()) :: {result, [call()]} when result: var
  def calls(mfas, fun, opts \\ []) do
    spawned? = Keyword.get(opts, :spawned, false)
    ensure_untraced!(spawned?)
    patterns = Enum.map(mfas, &saved_pattern/1)
    caller = self()
    tracer = spawn(fn -> collect(Process.monitor(caller), []) end)

    try do
      Enum.each(mfas, &:erlang.trace_pattern(&1, true, [:local]))
      if spawned?, do: :erlang.trace(:new_processes, true, [:call, {:tracer, tracer}])
      :erlang.trace(caller, true, [:call, {:tracer, tracer}])
      result = fun.()
      stop_tracing(caller, spawned?)
      await_delivery(if spawned?, do: :all, else: caller)
      send(tracer, {:dump, caller})

      receive do
        {:calls, ^tracer, calls} -> {result, calls}
      end
    after
      stop_tracing(caller, spawned?)
      Enum.each(patterns, &restore_pattern/1)
      stop_tracer(tracer)
    end
  end

  @spec calls_to([call()], module(), atom()) :: [list()]
  def calls_to(calls, module, function) do
    for {^module, ^function, args} <- calls, do: args
  end

  defp ensure_untraced!(spawned?) do
    targets = if spawned?, do: [self(), :new_processes], else: [self()]

    for target <- targets do
      case :erlang.trace_info(target, :flags) do
        {:flags, []} ->
          :ok

        {:flags, flags} ->
          raise ArgumentError,
                "#{inspect(target)} is already traced with #{inspect(flags)}; " <>
                  "ReqLLM.Test.CallTrace.calls/3 will not replace its tracer"
      end
    end
  end

  defp stop_tracing(caller, spawned?) do
    if spawned?, do: :erlang.trace(:new_processes, false, [:call])
    :erlang.trace(caller, false, [:call])
  end

  defp await_delivery(target) do
    ref = :erlang.trace_delivered(target)

    receive do
      {:trace_delivered, ^target, ^ref} -> :ok
    end
  end

  defp stop_tracer(tracer) do
    ref = Process.monitor(tracer)
    Process.exit(tracer, :kill)

    receive do
      {:DOWN, ^ref, :process, ^tracer, _reason} -> :ok
    end
  end

  defp saved_pattern({module, _, _} = mfa) do
    Code.ensure_loaded!(module)
    {:traced, traced} = :erlang.trace_info(mfa, :traced)

    if traced == :undefined do
      raise ArgumentError, "unknown trace target #{inspect(mfa)}"
    end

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

  defp collect(caller_ref, acc) do
    receive do
      {:trace, _pid, :call, {module, function, args}} ->
        collect(caller_ref, [{module, function, args} | acc])

      {:dump, from} ->
        send(from, {:calls, self(), Enum.reverse(acc)})
        collect(caller_ref, [])

      {:DOWN, ^caller_ref, :process, _pid, _reason} ->
        :ok
    end
  end
end

defmodule ReqLLM.TimeoutBudget do
  @moduledoc false

  alias ReqLLM.Error.API.Timeout

  @type budget_timeout :: pos_integer() | :infinity
  @type deadline :: :infinity | %{timeout: pos_integer(), expires_at: integer()}

  @spec total_timeout(keyword()) :: budget_timeout()
  def total_timeout(opts) do
    opts
    |> Keyword.get(:total_timeout, Application.get_env(:req_llm, :total_timeout, :infinity))
    |> validate_timeout!(:total_timeout)
  end

  @spec stream_idle_timeout(keyword()) :: {:configured, budget_timeout()} | :legacy
  def stream_idle_timeout(opts) do
    case Keyword.fetch(opts, :stream_idle_timeout) do
      {:ok, timeout} -> {:configured, validate_timeout!(timeout, :stream_idle_timeout)}
      :error -> configured_stream_idle_timeout()
    end
  end

  @spec deadline(keyword()) :: deadline()
  def deadline(opts) do
    case total_timeout(opts) do
      :infinity -> :infinity
      timeout -> %{timeout: timeout, expires_at: now() + timeout}
    end
  end

  @spec remaining(deadline()) :: budget_timeout() | 0
  def remaining(:infinity), do: :infinity

  def remaining(%{expires_at: expires_at}) do
    max(expires_at - now(), 0)
  end

  @spec error(:total | :stream_idle, integer() | nil) :: Timeout.t()
  def error(kind, timeout) do
    Timeout.exception(kind: kind, timeout: timeout)
  end

  @spec run(deadline(), (-> result) | (deadline() -> result), keyword()) ::
          result | {:error, Timeout.t()}
        when result: var
  def run(deadline, fun, opts \\ [])

  def run(:infinity, fun, _opts) when is_function(fun, 0) or is_function(fun, 1) do
    invoke_budget_fun(fun, :infinity)
  end

  def run(%{timeout: timeout} = deadline, fun, opts)
      when (is_function(fun, 0) or is_function(fun, 1)) and is_list(opts) do
    case remaining(deadline) do
      0 ->
        timeout_error_result(timeout, opts)

      rem_ms ->
        otel_ctx = current_otel_ctx()

        task =
          Task.Supervisor.async_nolink(ReqLLM.TaskSupervisor, fn ->
            attach_otel_ctx(otel_ctx)
            invoke_budget_fun(fun, deadline)
          end)

        resolve_task(task, Task.yield(task, rem_ms), timeout, opts)
    end
  end

  defp configured_stream_idle_timeout do
    case Application.fetch_env(:req_llm, :stream_idle_timeout) do
      {:ok, timeout} -> {:configured, validate_timeout!(timeout, :stream_idle_timeout)}
      :error -> :legacy
    end
  end

  defp validate_timeout!(:infinity, _key), do: :infinity
  defp validate_timeout!(timeout, _key) when is_integer(timeout) and timeout > 0, do: timeout

  defp validate_timeout!(timeout, key) do
    raise ReqLLM.Error.Invalid.Parameter.exception(
            parameter: "#{key} must be a positive integer or :infinity, got: #{inspect(timeout)}"
          )
  end

  defp invoke_budget_fun(fun, _deadline) when is_function(fun, 0), do: fun.()
  defp invoke_budget_fun(fun, deadline) when is_function(fun, 1), do: fun.(deadline)

  defp current_otel_ctx do
    case otel_ctx_module() do
      nil -> nil
      mod -> Function.capture(mod, :get_current, 0).()
    end
  end

  defp attach_otel_ctx(nil), do: :ok

  defp attach_otel_ctx(ctx) do
    case otel_ctx_module() do
      nil -> :ok
      mod -> Function.capture(mod, :attach, 1).(ctx)
    end

    :ok
  end

  defp otel_ctx_module do
    mod = :erlang.binary_to_existing_atom("otel_ctx", :utf8)

    if Code.ensure_loaded?(mod) and function_exported?(mod, :get_current, 0) and
         function_exported?(mod, :attach, 1) do
      mod
    else
      nil
    end
  rescue
    ArgumentError -> nil
  end

  defp resolve_task(_task, {:ok, result}, _timeout, _opts), do: result

  defp resolve_task(_task, {:exit, reason}, _timeout, _opts) do
    propagate_task_exit(reason)
  end

  defp resolve_task(task, nil, timeout, opts) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        propagate_task_exit(reason)

      nil ->
        timeout_error_result(timeout, opts)
    end
  end

  defp timeout_error_result(timeout, opts) do
    err = error(:total, timeout)

    case Keyword.get(opts, :on_timeout) do
      callback when is_function(callback, 1) -> callback.(err)
      _other -> :ok
    end

    {:error, err}
  end

  defp propagate_task_exit({%{__exception__: true} = exception, stacktrace})
       when is_list(stacktrace) do
    reraise exception, stacktrace
  end

  defp propagate_task_exit(reason), do: exit(reason)

  defp now, do: System.monotonic_time(:millisecond)
end

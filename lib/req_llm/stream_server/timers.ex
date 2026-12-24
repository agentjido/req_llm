defmodule ReqLLM.StreamServer.Timers do
  @moduledoc false

  alias ReqLLM.StreamServer.Chunks

  @spec reset_metadata_waiter_timeouts(ReqLLM.StreamServer.t(), [ReqLLM.StreamChunk.t()]) ::
          ReqLLM.StreamServer.t()
  def reset_metadata_waiter_timeouts(state, chunks) do
    if Enum.any?(chunks, &Chunks.semantic_progress_chunk?/1) do
      waiting_callers = Enum.map(state.waiting_callers, &reset_metadata_waiter_timeout/1)
      %{state | waiting_callers: waiting_callers}
    else
      state
    end
  end

  defp reset_metadata_waiter_timeout(%{type: :metadata, timeout: timeout} = caller)
       when is_integer(timeout) do
    cancel_waiting_caller_timer(caller)
    token = make_ref()
    %{caller | token: token, timer: start_waiting_caller_timer(token, timeout)}
  end

  defp reset_metadata_waiter_timeout(caller), do: caller

  @spec start_waiting_caller_timer(reference(), timeout()) :: reference() | nil
  def start_waiting_caller_timer(_token, :infinity), do: nil

  def start_waiting_caller_timer(token, timeout) do
    Process.send_after(self(), {:caller_timeout, token}, timeout)
  end

  @spec cancel_waiting_caller_timer(ReqLLM.StreamServer.waiting_caller()) :: :ok
  def cancel_waiting_caller_timer(%{timer: nil}), do: :ok

  def cancel_waiting_caller_timer(%{timer: timer}) do
    Process.cancel_timer(timer, async: true, info: false)
  end

  @spec start_timeout_budgets(ReqLLM.StreamServer.t()) :: ReqLLM.StreamServer.t()
  def start_timeout_budgets(state) do
    state
    |> cancel_timeout_budgets()
    |> start_total_timeout()
    |> start_stream_idle_timeout()
  end

  defp start_total_timeout(%{total_timeout: timeout} = state) when is_integer(timeout) do
    token = make_ref()
    remaining = total_timeout_remaining(state.total_timeout_deadline, timeout)
    timer = Process.send_after(self(), {:timeout_budget, :total, token}, remaining)
    %{state | total_timeout_timer: timer, total_timeout_token: token}
  end

  defp start_total_timeout(state), do: state

  defp total_timeout_remaining(%{expires_at: _expires_at} = deadline, _timeout) do
    ReqLLM.TimeoutBudget.remaining(deadline)
  end

  defp total_timeout_remaining(_deadline, timeout), do: timeout

  defp start_stream_idle_timeout(%{stream_idle_timeout: timeout} = state)
       when is_integer(timeout) do
    token = make_ref()
    timer = Process.send_after(self(), {:timeout_budget, :stream_idle, token}, timeout)
    %{state | stream_idle_timeout_timer: timer, stream_idle_timeout_token: token}
  end

  defp start_stream_idle_timeout(state), do: state

  @spec reset_stream_idle_timeout(ReqLLM.StreamServer.t(), [ReqLLM.StreamChunk.t()]) ::
          ReqLLM.StreamServer.t()
  def reset_stream_idle_timeout(state, chunks) do
    if Enum.any?(chunks, &Chunks.semantic_progress_chunk?/1) do
      state
      |> cancel_stream_idle_timeout()
      |> start_stream_idle_timeout()
    else
      state
    end
  end

  @spec cancel_timeout_budgets(ReqLLM.StreamServer.t()) :: ReqLLM.StreamServer.t()
  def cancel_timeout_budgets(state) do
    state
    |> cancel_total_timeout()
    |> cancel_stream_idle_timeout()
  end

  defp cancel_total_timeout(%{total_timeout_timer: nil} = state), do: state

  defp cancel_total_timeout(%{total_timeout_timer: timer} = state) do
    Process.cancel_timer(timer, async: true, info: false)
    %{state | total_timeout_timer: nil, total_timeout_token: nil}
  end

  defp cancel_stream_idle_timeout(%{stream_idle_timeout_timer: nil} = state), do: state

  defp cancel_stream_idle_timeout(%{stream_idle_timeout_timer: timer} = state) do
    Process.cancel_timer(timer, async: true, info: false)
    %{state | stream_idle_timeout_timer: nil, stream_idle_timeout_token: nil}
  end

  defp ready_to_stop?(state) do
    terminal_status?(state.status) and state.metadata_delivered? and state.terminal_delivered? and
      :queue.is_empty(state.queue)
  end

  @spec finalize_lifecycle(ReqLLM.StreamServer.t()) ::
          {:stop, ReqLLM.StreamServer.t()} | {:continue, ReqLLM.StreamServer.t()}
  def finalize_lifecycle(state) do
    cond do
      ready_to_stop?(state) ->
        {:stop, cancel_completion_cleanup(state)}

      should_schedule_completion_cleanup?(state) ->
        {:continue, ensure_completion_cleanup_timer(state)}

      true ->
        {:continue, cancel_completion_cleanup(state)}
    end
  end

  @spec should_schedule_completion_cleanup?(ReqLLM.StreamServer.t()) :: boolean()
  def should_schedule_completion_cleanup?(state) do
    terminal_status?(state.status) and state.metadata_delivered? and not state.stream_requested? and
      not state.terminal_delivered? and is_integer(state.completion_cleanup_after) and
      state.completion_cleanup_after >= 0
  end

  @spec terminal_status?(term()) :: boolean()
  def terminal_status?(:done), do: true

  def terminal_status?({:error, _reason}), do: true

  def terminal_status?(_status), do: false

  defp ensure_completion_cleanup_timer(%{completion_cleanup_timer: nil} = state) do
    token = make_ref()

    timer =
      Process.send_after(self(), {:completion_cleanup, token}, state.completion_cleanup_after)

    %{state | completion_cleanup_timer: timer, completion_cleanup_token: token}
  end

  defp ensure_completion_cleanup_timer(state), do: state

  @spec cancel_completion_cleanup(ReqLLM.StreamServer.t()) :: ReqLLM.StreamServer.t()
  def cancel_completion_cleanup(%{completion_cleanup_timer: nil} = state), do: state

  def cancel_completion_cleanup(%{completion_cleanup_timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | completion_cleanup_timer: nil, completion_cleanup_token: nil}
  end
end

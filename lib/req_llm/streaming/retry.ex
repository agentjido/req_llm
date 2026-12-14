defmodule ReqLLM.Streaming.Retry do
  @moduledoc """
  Retry wrapper for Finch streaming requests.

  Streaming retries are intentionally conservative: only transient transport
  failures that happen before any response body data is emitted are retried.
  This avoids duplicating partial model output when a stream has already begun.

  Also handles 429 rate limit errors with retry-after header support.
  """

  alias ReqLLM.HTTP.ErrorMapping
  alias ReqLLM.HTTP.RetryPolicy

  @type callback_acc :: term()
  @type callback :: (term(), callback_acc() -> callback_acc())
  @type stream_fun ::
          (Finch.Request.t(), atom(), term(), (term(), term() -> term()), keyword() ->
             {:ok, term()} | {:error, term(), term()})

  @spec stream(
          Finch.Request.t(),
          atom(),
          callback_acc(),
          callback(),
          keyword(),
          stream_fun()
        ) :: {:ok, callback_acc()} | {:error, term(), callback_acc()}
  def stream(request, finch_name, acc, callback, opts, stream_fun \\ &Finch.stream/5) do
    transport_opts =
      Keyword.take(opts, [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy])

    run = fn state -> stream_fun.(request, finch_name, state, &event/2, transport_opts) end

    initial = %{
      callback: callback,
      acc: acc,
      status: nil,
      headers: [],
      chunks: [],
      received?: false
    }

    attempt(run, initial, opts, 0)
  end

  defp attempt(run, initial, opts, index) do
    started = System.monotonic_time()

    case run.(initial) do
      {:ok, %{status: status} = state} when is_integer(status) and status >= 400 ->
        failed(state, :http_error, {run, initial, opts, index, started})

      {:ok, state} ->
        {:ok, state.acc}

      {:error, reason, state} ->
        failed(state, reason, {run, initial, opts, index, started})
    end
  end

  defp failed(state, reason, {run, initial, opts, index, started}) do
    limit = Keyword.get(opts, :max_retries, RetryPolicy.default_max_retries())
    policy = [status: state.status, max_retries: limit]

    case RetryPolicy.decide(:stream, index, reason, state.headers, policy) do
      {:retry, delay} when not state.received? ->
        notify = opts[:on_retry]

        if notify do
          duration = System.monotonic_time() - started
          notify.(ReqLLM.Telemetry.retry_event(index, limit, delay, duration, state.status))
        end

        if delay > 0, do: Process.sleep(delay)
        attempt(run, initial, opts, index + 1)

      _ ->
        final_error(state, reason)
    end
  end

  defp final_error(%{status: status} = state, _) when is_integer(status) and status >= 400 do
    acc = state.callback.({:status, status}, state.acc)
    acc = if state.headers == [], do: acc, else: state.callback.({:headers, state.headers}, acc)
    body = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    {:error,
     ErrorMapping.from_response(:stream, status, state.headers, body, use_body_as_reason?: true),
     acc}
  end

  defp final_error(state, reason), do: {:error, reason, state.acc}

  defp event({:status, status} = event, state), do: emit(event, %{state | status: status})
  defp event({:headers, headers} = event, state), do: emit(event, %{state | headers: headers})

  defp event({:data, chunk}, %{status: status} = state) when is_integer(status) and status >= 400,
    do: %{state | chunks: [chunk | state.chunks]}

  defp event({:data, _} = event, state), do: emit(event, %{state | received?: true})
  defp event(event, state), do: emit(event, state)

  defp emit(_, %{status: status} = state) when is_integer(status) and status >= 400, do: state
  defp emit(event, state), do: %{state | acc: state.callback.(event, state.acc)}
end

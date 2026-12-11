defmodule ReqLLM.RetryPolicy do
  @moduledoc false

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.HTTP.Response

  @default_max_retries 3
  @buffered_transport_reasons [:closed, :timeout, :econnrefused]
  @stream_transport_reasons [:closed, :timeout, :econnrefused, :pool_not_available]
  @buffered_statuses [408, 429, 500, 502, 503, 504, 529]
  @stream_default_delay 1_000
  @stream_pool_delay 250
  @codex_transport_reasons [:closed, :timeout, :econnrefused]
  @codex_statuses [429, 500, 502, 503, 504]

  @type source :: :buffered | :stream | :operation | :codex
  @type decision :: :halt | {:retry, non_neg_integer()}

  @doc """
  Decides whether a failed attempt is retried and after which delay.

  `attempt` counts from 0. Accepts either `(source, attempt, max_retries, target, opts)`
  or `(source, attempt, target, headers, opts \\ [])`, where `target` is a
  `ReqLLM.HTTP.Response`, transport exception (`Finch.TransportError`,
  `Mint.TransportError`, `ReqLLM.Error.API.Request`), or stream failure reason.
  """
  @spec decide(source(), non_neg_integer(), term(), term()) :: decision()
  @spec decide(source(), non_neg_integer(), term(), term(), keyword()) :: decision()
  def decide(source, attempt, arg3, arg4, opts \\ [])

  def decide(source, attempt, max_retries, target, opts)
      when is_integer(max_retries) and max_retries >= 0 and not is_list(target) and
             not is_nil(target) do
    if within_budget?(attempt, max_retries) do
      merged_opts = Keyword.put_new(opts, :max_retries, max_retries)
      do_decide(source, attempt, target, extract_headers(target), merged_opts)
    else
      :halt
    end
  end

  def decide(source, attempt, target, headers, opts) do
    do_decide(source, attempt, target, headers, opts)
  end

  @doc """
  Whether `attempt` still has a retry left within `max_retries`.
  """
  @spec within_budget?(non_neg_integer(), term()) :: boolean()
  def within_budget?(attempt, max_retries) when is_integer(max_retries) do
    attempt < max_retries
  end

  def within_budget?(_attempt, _max_retries), do: false

  @doc """
  The default retry budget of buffered and streaming HTTP paths.
  """
  @spec default_max_retries() :: non_neg_integer()
  def default_max_retries, do: @default_max_retries

  @doc """
  The HTTP statuses the `:buffered` path retries by default.
  """
  @spec default_retry_statuses() :: [pos_integer()]
  def default_retry_statuses, do: @buffered_statuses

  @doc """
  Whether a transport failure reason is transient on the given path.
  """
  @spec retryable_transport?(source(), term()) :: boolean()
  def retryable_transport?(:buffered, reason),
    do: normalize_reason(reason) in @buffered_transport_reasons

  def retryable_transport?(:operation, reason),
    do: normalize_reason(reason) in @buffered_transport_reasons

  def retryable_transport?(:stream, reason),
    do: normalize_reason(reason) in @stream_transport_reasons

  def retryable_transport?(:codex, reason),
    do: normalize_reason(reason) in @codex_transport_reasons

  @doc """
  Computes the default retry delay in milliseconds when a custom retry callback returns `true`.
  """
  @spec default_delay(:buffered | :stream, non_neg_integer(), Response.t() | nil, term()) ::
          non_neg_integer()
  def default_delay(:stream, _attempt, nil, error) do
    if extract_transport_reason(error) == :pool_not_available, do: @stream_pool_delay, else: 0
  end

  def default_delay(:stream, _attempt, %Response{} = response, _error) do
    stream_retry_after(response)
  end

  def default_delay(:buffered, _attempt, nil, _error), do: 0

  def default_delay(:buffered, attempt, %Response{} = response, _error) do
    buffered_retry_after(response) || backoff(attempt, :rand.uniform())
  end

  @doc """
  Extracts an atom transport reason from a transport exception, API error, or wrapper tuple.
  """
  @spec extract_transport_reason(term()) :: atom() | nil
  def extract_transport_reason(%Mint.TransportError{reason: reason}) when is_atom(reason),
    do: reason

  def extract_transport_reason(%Finch.TransportError{reason: reason})
      when is_atom(reason) and not is_nil(reason),
      do: reason

  def extract_transport_reason(%Finch.TransportError{source: source}),
    do: extract_transport_reason(source)

  def extract_transport_reason(%Finch.Error{reason: reason}) when is_atom(reason), do: reason

  def extract_transport_reason(%RequestError{cause: cause}) when not is_nil(cause),
    do: extract_transport_reason(cause)

  def extract_transport_reason({wrapper, inner})
      when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed] do
    extract_transport_reason(inner)
  end

  def extract_transport_reason(%{reason: reason}) when is_atom(reason), do: reason

  def extract_transport_reason(reason)
      when is_atom(reason) and reason not in [nil, true, false],
      do: reason

  def extract_transport_reason(_other), do: nil

  defp do_decide(:operation, attempt, target, headers, opts) do
    do_decide(:buffered, attempt, target, headers, opts)
  end

  defp do_decide(:buffered, attempt, error, headers, opts) do
    if budget_exhausted?(attempt, opts) do
      :halt
    else
      decide_buffered_target(attempt, error, headers, opts)
    end
  end

  defp do_decide(:stream, attempt, target, headers, opts) do
    max_retries = Keyword.get(opts, :max_retries, @default_max_retries)
    status = Keyword.get(opts, :status) || extract_status(target)
    effective_headers = headers || extract_headers(target)
    allowed_statuses = Keyword.get(opts, :retry_statuses, [429])

    cond do
      not within_budget?(attempt, max_retries) ->
        :halt

      is_integer(status) and status in allowed_statuses ->
        {:retry, stream_retry_after(effective_headers)}

      is_integer(status) and status >= 400 ->
        :halt

      true ->
        stream_transport_decision(target)
    end
  end

  defp do_decide(:codex, attempt, error, _headers, opts) do
    case {budget_exhausted?(attempt, opts), codex_retryable?(error)} do
      {false, true} -> {:retry, codex_delay(attempt, Keyword.get(opts, :request))}
      _other -> :halt
    end
  end

  defp budget_exhausted?(attempt, opts) do
    case Keyword.fetch(opts, :max_retries) do
      {:ok, max_retries} -> not within_budget?(attempt, max_retries)
      :error -> false
    end
  end

  defp decide_buffered_target(attempt, error, headers, opts) do
    case buffered_failure(error) do
      {:transport, reason} when reason in @buffered_transport_reasons ->
        {:retry, 0}

      {:status, status} ->
        if status in Keyword.get(opts, :retry_statuses, @buffered_statuses) do
          effective_headers = headers || extract_headers(error)
          {:retry, buffered_retry_after(effective_headers) || backoff(attempt, random(opts))}
        else
          :halt
        end

      _other ->
        :halt
    end
  end

  defp buffered_failure(%Response{status: status}) when is_integer(status),
    do: {:status, status}

  defp buffered_failure(%RequestError{status: status}) when is_integer(status),
    do: {:status, status}

  defp buffered_failure(error) do
    case extract_transport_reason(error) do
      reason when is_atom(reason) and not is_nil(reason) -> {:transport, reason}
      _other -> :other
    end
  end

  defp codex_retryable?(%Response{status: status}), do: status in @codex_statuses

  defp codex_retryable?(%RequestError{status: status}) when is_integer(status),
    do: status in @codex_statuses

  defp codex_retryable?(error) do
    extract_transport_reason(error) in @codex_transport_reasons
  end

  defp codex_delay(attempt, request) do
    retry_count =
      case request do
        %{options: %{retry_count: n}} when is_integer(n) and n >= 0 -> max(attempt, n)
        %{private: %{retry_count: n}} when is_integer(n) and n >= 0 -> max(attempt, n)
        _other -> attempt
      end

    min(1_000 * Integer.pow(2, retry_count), 8_000)
  end

  defp normalize_reason(reason) when is_atom(reason), do: reason
  defp normalize_reason(error), do: extract_transport_reason(error)

  defp extract_status(%Response{status: status}) when is_integer(status), do: status
  defp extract_status(%RequestError{status: status}) when is_integer(status), do: status
  defp extract_status(_target), do: nil

  defp extract_headers(%Response{} = response), do: response
  defp extract_headers(%RequestError{headers: headers}), do: headers
  defp extract_headers(_target), do: nil

  defp random(opts), do: Keyword.get(opts, :random, &:rand.uniform/0).()

  defp backoff(retry_count, random) do
    trunc(Integer.pow(2, retry_count) * 1_000 * (1 - 0.1 * random))
  end

  defp buffered_retry_after(nil), do: nil
  defp buffered_retry_after(source), do: Response.retry_after_ms(source)

  defp stream_transport_decision(reason) do
    case extract_transport_reason(reason) do
      :pool_not_available -> {:retry, @stream_pool_delay}
      extracted when extracted in @stream_transport_reasons -> {:retry, 0}
      _none -> :halt
    end
  end

  defp stream_retry_after(nil), do: @stream_default_delay

  defp stream_retry_after(source) do
    Response.retry_after_ms(source) || @stream_default_delay
  end
end

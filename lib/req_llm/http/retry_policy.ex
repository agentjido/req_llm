defmodule ReqLLM.HTTP.RetryPolicy do
  @moduledoc false

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.HTTP.Response

  @default_max_retries 3
  @transport_reasons [:closed, :timeout, :econnrefused]
  @stream_transport_reasons [:pool_not_available | @transport_reasons]
  @buffered_statuses [408, 429, 500, 502, 503, 504, 529]
  @stream_default_delay 1_000
  @stream_pool_delay 250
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
    limit = Keyword.get(opts, :max_retries, max_retries)

    if is_integer(limit) and within_budget?(attempt, min(limit, max_retries)) do
      do_decide(source, attempt, target, extract_headers(target), opts)
    else
      :halt
    end
  end

  def decide(source, attempt, target, headers, opts) do
    allowed? =
      case Keyword.fetch(opts, :max_retries) do
        {:ok, limit} -> within_budget?(attempt, limit)
        :error -> source != :stream or within_budget?(attempt, @default_max_retries)
      end

    if allowed?, do: do_decide(source, attempt, target, headers, opts), else: :halt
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
  def retryable_transport?(:stream, reason),
    do: extract_transport_reason(reason) in @stream_transport_reasons

  def retryable_transport?(source, reason) when source in [:buffered, :operation, :codex],
    do: extract_transport_reason(reason) in @transport_reasons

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
    buffered_delay(response, attempt, [])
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

  defp do_decide(:stream, _attempt, target, headers, opts) do
    status = Keyword.get(opts, :status) || extract_status(target)
    effective_headers = headers || extract_headers(target)

    cond do
      status == 429 ->
        {:retry, stream_retry_after(effective_headers)}

      is_integer(status) and status >= 400 ->
        :halt

      true ->
        stream_transport_decision(target)
    end
  end

  defp do_decide(:codex, attempt, error, _headers, opts) do
    if codex_retryable?(error),
      do: {:retry, codex_delay(attempt, Keyword.get(opts, :request))},
      else: :halt
  end

  defp do_decide(source, attempt, error, headers, opts) when source in [:operation, :buffered] do
    case extract_status(error) do
      nil ->
        if retryable_transport?(source, error), do: {:retry, 0}, else: :halt

      status ->
        if status in Keyword.get(opts, :retry_statuses, @buffered_statuses) do
          {:retry, buffered_delay(headers || extract_headers(error), attempt, opts)}
        else
          :halt
        end
    end
  end

  defp codex_retryable?(%Response{status: status}), do: status in @codex_statuses

  defp codex_retryable?(%RequestError{status: status}) when is_integer(status),
    do: status in @codex_statuses

  defp codex_retryable?(error) do
    retryable_transport?(:codex, error)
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

  defp extract_status(%Response{status: status}) when is_integer(status), do: status
  defp extract_status(%RequestError{status: status}) when is_integer(status), do: status
  defp extract_status(_target), do: nil

  defp extract_headers(%Response{} = response), do: response
  defp extract_headers(%RequestError{headers: headers}), do: headers
  defp extract_headers(_target), do: nil

  defp buffered_delay(headers, attempt, opts) do
    retry_after(headers) || backoff(attempt, Keyword.get(opts, :random, &:rand.uniform/0).())
  end

  defp backoff(retry_count, random) do
    trunc(Integer.pow(2, retry_count) * 1_000 * (1 - 0.1 * random))
  end

  defp retry_after(nil), do: nil
  defp retry_after(source), do: Response.retry_after_ms(source)

  defp stream_transport_decision(reason) do
    case extract_transport_reason(reason) do
      :pool_not_available -> {:retry, @stream_pool_delay}
      extracted when extracted in @stream_transport_reasons -> {:retry, 0}
      _none -> :halt
    end
  end

  defp stream_retry_after(source), do: retry_after(source) || @stream_default_delay
end

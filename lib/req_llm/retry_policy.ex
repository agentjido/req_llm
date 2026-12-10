defmodule ReqLLM.RetryPolicy do
  @moduledoc false

  alias ReqLLM.Streaming.Failure

  @default_max_retries 3
  @buffered_transport_reasons [:closed, :timeout, :econnrefused]
  @stream_transport_reasons [:closed, :timeout, :econnrefused, :pool_not_available]
  @buffered_statuses [408, 429, 500, 502, 503, 504, 529]
  @wrapped_transport_modules [Finch.TransportError, Mint.TransportError, Req.TransportError]
  @stream_default_delay 1000
  @stream_pool_delay 250
  @codex_transport_reasons [:closed, :timeout, :econnrefused]
  @codex_statuses [429, 500, 502, 503, 504]

  @type source :: :buffered | :stream | :codex
  @type decision :: :halt | {:retry, integer()}

  @doc """
  Decides whether a failed attempt is retried and after which delay.

  `attempt` counts from 0. `error` is the failure as the path sees it: a
  `Req.Response`, an exception, or a stream failure reason. `headers` carries
  the `Retry-After` source: a `Req.Response`, a header map or list, or `nil`.

  Options:

    * `:max_retries` - the retry budget, defaults to 3
    * `:retry_statuses` - the retried HTTP statuses on the `:buffered` path
    * `:status` - the HTTP status seen on the `:stream` path, or `nil`
    * `:random` - a zero-arity function returning a float in `(0, 1]`,
      defaults to `:rand.uniform/0`

    * `:request` - the `Req.Request` on the `:codex` path

  The `:buffered` path leaves the budget to Req, so it answers `{:retry, delay}`
  for a retryable failure at any attempt. The `:stream` path answers `:halt`
  once `attempt` reaches `:max_retries`.

  The `:codex` path is the OpenAI Codex rule: it retries a `Req.TransportError`
  for `:closed`, `:timeout`, or `:econnrefused` and a `Req.Response` with status
  429, 500, 502, 503, or 504, after `min(1000 * 2^n, 8000)` ms without jitter.
  It ignores `attempt` and `headers`; `n` is the `:retry_count` option of the
  `:request`, read only for a retried failure, or 0 when unset.
  """
  @spec decide(source(), non_neg_integer(), term(), term(), keyword()) :: decision()
  def decide(:buffered, attempt, error, headers, opts) do
    case buffered_failure(error) do
      {:transport, reason} when reason in @buffered_transport_reasons ->
        {:retry, 0}

      {:status, status} ->
        if status in Keyword.get(opts, :retry_statuses, @buffered_statuses) do
          {:retry, buffered_retry_after(headers) || backoff(attempt, random(opts))}
        else
          :halt
        end

      _other ->
        :halt
    end
  end

  def decide(:stream, attempt, reason, headers, opts) do
    status = Keyword.get(opts, :status)

    cond do
      not within_budget?(attempt, Keyword.get(opts, :max_retries, @default_max_retries)) -> :halt
      status == 429 -> {:retry, stream_retry_after(headers)}
      is_integer(status) and status >= 400 -> :halt
      true -> stream_transport_decision(reason)
    end
  end

  def decide(:codex, _attempt, error, _headers, opts) do
    if codex_retryable?(error) do
      {:retry, codex_delay(Keyword.fetch!(opts, :request))}
    else
      :halt
    end
  end

  @doc """
  Whether `attempt` still has a retry left within `max_retries`.
  """
  @spec within_budget?(non_neg_integer(), term()) :: boolean()
  def within_budget?(attempt, max_retries), do: attempt < max_retries

  @doc """
  The default retry budget of both paths.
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
  def retryable_transport?(:buffered, reason), do: reason in @buffered_transport_reasons
  def retryable_transport?(:stream, reason), do: reason in @stream_transport_reasons

  defp buffered_failure(%Req.TransportError{reason: reason}), do: {:transport, reason}

  defp buffered_failure(%Req.Response{status: status}) when is_integer(status),
    do: {:status, status}

  defp buffered_failure(%ReqLLM.Error.API.Request{status: status}) when is_integer(status),
    do: {:status, status}

  defp buffered_failure(%ReqLLM.Error.API.Request{cause: %{__struct__: mod, reason: reason}})
       when mod in @wrapped_transport_modules,
       do: {:transport, reason}

  defp buffered_failure(_error), do: :other

  defp codex_retryable?(%Req.TransportError{reason: reason}),
    do: reason in @codex_transport_reasons

  defp codex_retryable?(%Req.Response{status: status}), do: status in @codex_statuses
  defp codex_retryable?(_error), do: false

  defp codex_delay(request) do
    retry_count = request.options[:retry_count] || 0
    min(1_000 * trunc(:math.pow(2, retry_count)), 8_000)
  end

  defp random(opts), do: Keyword.get(opts, :random, &:rand.uniform/0).()

  defp backoff(retry_count, random) do
    trunc(Integer.pow(2, retry_count) * 1000 * (1 - 0.1 * random))
  end

  defp buffered_retry_after(nil), do: nil

  defp buffered_retry_after(%Req.Response{} = response) do
    Req.Response.get_retry_after(response)
  rescue
    _exception in [ArgumentError, CaseClauseError] -> nil
  end

  defp buffered_retry_after(headers), do: buffered_retry_after(Req.Response.new(headers: headers))

  defp stream_transport_decision(reason) do
    case Failure.classify(reason) do
      {:transport, :pool_not_available, true} -> {:retry, @stream_pool_delay}
      {:transport, _reason, true} -> {:retry, 0}
      _classification -> :halt
    end
  end

  defp stream_retry_after(headers) when is_list(headers) do
    retry_after =
      Enum.find_value(headers, fn
        {name, value} when is_binary(name) or is_list(name) ->
          name_str = if is_list(name), do: List.first(name), else: name

          if String.downcase(name_str) == "retry-after" do
            if is_list(value), do: List.first(value), else: value
          else
            nil
          end

        _ ->
          nil
      end)

    case retry_after do
      nil ->
        @stream_default_delay

      value when is_binary(value) ->
        case Integer.parse(value) do
          {seconds, _} -> seconds * 1000
          :error -> @stream_default_delay
        end

      value when is_integer(value) and value > 0 ->
        value * 1000

      _ ->
        @stream_default_delay
    end
  end

  defp stream_retry_after(_headers), do: @stream_default_delay
end

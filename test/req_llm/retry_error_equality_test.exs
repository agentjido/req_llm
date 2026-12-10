defmodule ReqLLM.RetryErrorEqualityTest.OldStepRetry do
  @moduledoc false

  @transient_reasons [:closed, :timeout, :econnrefused]
  @transient_statuses [408, 429, 500, 502, 503, 504, 529]

  def should_retry?(request, %Req.TransportError{reason: reason})
      when reason in @transient_reasons do
    retry(request, 0, nil)
  end

  def should_retry?(request, %Req.Response{status: status} = response)
      when is_integer(status) do
    retry_status(request, status, fn -> retry_after(response) end)
  end

  def should_retry?(request, %ReqLLM.Error.API.Request{status: status, headers: headers})
      when is_integer(status) do
    retry_status(request, status, fn -> retry_after(headers) end)
  end

  def should_retry?(request, %ReqLLM.Error.API.Request{
        cause: %{__struct__: mod, reason: reason}
      })
      when mod in [Finch.TransportError, Mint.TransportError, Req.TransportError] and
             reason in @transient_reasons do
    retry(request, 0, nil)
  end

  def should_retry?(_request, _response_or_exception), do: false

  defp retry_status(request, status, delay_fun) do
    if status in Req.Request.get_private(request, :req_llm_retry_statuses, @transient_statuses) do
      retry(request, delay_fun.(), status)
    else
      false
    end
  end

  defp retry(request, delay, http_status) do
    retry_count = Req.Request.get_private(request, :req_retry_count, 0)
    max_retries = Req.Request.get_option(request, :max_retries, 3)
    started_at = Req.Request.get_private(request, :req_llm_attempt_started_at)
    delay = delay || backoff(retry_count)

    duration =
      if is_integer(started_at) do
        System.monotonic_time() - started_at
      else
        0
      end

    if retry_count < max_retries do
      ReqLLM.Telemetry.retry_request(ReqLLM.Telemetry.request_context(request), %{
        attempt: retry_count + 1,
        next_attempt: retry_count + 2,
        max_retries: max_retries,
        delay: delay,
        duration: duration,
        http_status: http_status
      })
    end

    {:delay, delay}
  end

  defp backoff(retry_count) do
    trunc(Integer.pow(2, retry_count) * 1000 * (1 - 0.1 * :rand.uniform()))
  end

  defp retry_after(nil), do: nil

  defp retry_after(%Req.Response{} = response) do
    Req.Response.get_retry_after(response)
  rescue
    _exception in [ArgumentError, CaseClauseError] -> nil
  end

  defp retry_after(headers), do: retry_after(Req.Response.new(headers: headers))
end

defmodule ReqLLM.RetryErrorEqualityTest.OldStepError do
  @moduledoc false

  require ReqLLM.Debug, as: Debug

  def handle({request, %Req.Response{} = response}) do
    error = convert_response_to_error(request, response)
    {request, error}
  end

  def handle({request, exception}) when is_exception(exception) do
    error = convert_exception_to_error(request, exception)
    {request, error}
  end

  defp convert_response_to_error(request, response) do
    reason = determine_error_reason(response)

    ReqLLM.Error.API.Request.exception(
      reason: reason,
      status: response.status,
      response_body: response.body,
      request_body: request.body,
      cause: nil,
      headers: response.headers
    )
  end

  defp convert_exception_to_error(request, %ReqLLM.Error.API.Response{} = exception) do
    api_message =
      case exception.response_body do
        nil -> nil
        body -> extract_api_error_message(body)
      end

    reason =
      if is_binary(api_message) and api_message != "" do
        "#{Exception.message(exception)}: #{api_message}"
      else
        Exception.message(exception)
      end

    Debug.dbug(
      fn ->
        "OpenAI error response (#{exception.status}): #{inspect(exception.response_body)}"
      end,
      component: :error
    )

    ReqLLM.Error.API.Request.exception(
      reason: reason,
      status: exception.status,
      response_body: exception.response_body,
      request_body: request.body,
      cause: exception,
      headers: exception.headers
    )
  end

  defp convert_exception_to_error(request, %ReqLLM.Error.API.Request{} = exception) do
    ReqLLM.Error.API.Request.exception(
      reason: exception.reason,
      status: exception.status,
      response_body: exception.response_body,
      request_body: exception.request_body || request.body,
      cause: exception.cause,
      headers: exception.headers,
      provider_code: exception.provider_code,
      retryable: exception.retryable
    )
  end

  defp convert_exception_to_error(request, exception) do
    reason = Exception.message(exception)

    ReqLLM.Error.API.Request.exception(
      reason: reason,
      status: nil,
      response_body: nil,
      request_body: request.body,
      cause: exception
    )
  end

  @error_messages %{
    400 => "Bad Request - Invalid parameters or malformed request",
    401 => "Unauthorized - Invalid or missing API key",
    403 => "Forbidden - Insufficient permissions or quota exceeded",
    404 => "Not Found - Endpoint or resource not found",
    429 => "Rate Limited - Too many requests"
  }

  defp determine_error_reason(%{status: status, body: body}) do
    api_message = extract_api_error_message(body)

    cond do
      api_message -> api_message
      status >= 500 -> "Server Error - Internal API error"
      true -> Map.get(@error_messages, status, "HTTP Error #{status}")
    end
  end

  defp extract_api_error_message(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> extract_api_error_message(decoded)
      {:error, _} -> nil
    end
  end

  defp extract_api_error_message(%{"error" => %{"message" => message}}) when is_binary(message) do
    message
  end

  defp extract_api_error_message(%{"error" => message}) when is_binary(message) do
    message
  end

  defp extract_api_error_message(%{"message" => message}) when is_binary(message) do
    message
  end

  defp extract_api_error_message(%{"detail" => message}) when is_binary(message) do
    message
  end

  defp extract_api_error_message(%{"details" => message}) when is_binary(message) do
    message
  end

  defp extract_api_error_message(%{"error_description" => message}) when is_binary(message) do
    message
  end

  defp extract_api_error_message(_), do: nil
end

defmodule ReqLLM.RetryErrorEqualityTest.OldFailure do
  @moduledoc false

  alias ReqLLM.MapAccess

  require Logger

  @retryable_transport_reasons [:closed, :timeout, :econnrefused, :pool_not_available]

  def classify(%ReqLLM.Error.API.Request{status: status} = error) when is_integer(status) do
    provider_code = error.provider_code || provider_code(error.response_body)
    retryable = boolean_or_default(error.retryable, retryable_status?(status))
    {:api, status, provider_code, retryable}
  end

  def classify(%ReqLLM.Error.API.Request{cause: cause}) when not is_nil(cause) do
    classify(cause)
  end

  def classify(%Finch.TransportError{} = error) do
    transport_classification(transport_reason(error))
  end

  def classify(%{__struct__: module, reason: reason})
      when module in [Mint.TransportError, Req.TransportError, Finch.Error] do
    transport_classification(reason)
  end

  def classify(reason) when reason in [:cancelled, :canceled], do: :cancelled

  def classify({wrapper, reason})
      when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed] do
    classify(reason)
  end

  def classify(_reason), do: :unknown

  def log(reason) do
    case classify(reason) do
      {:api, status, provider_code, retryable} = classification ->
        Logger.warning(
          "Streaming provider/API request failed: " <>
            "status=#{status}, " <>
            "provider_code=#{inspect(provider_code)}, " <>
            "retryable=#{retryable}, " <>
            "reason=#{inspect(reason)}"
        )

        classification

      {:transport, transport_reason, retryable} = classification ->
        Logger.error(
          "Finch streaming transport failed: " <>
            "reason=#{inspect(transport_reason)}, " <>
            "retryable=#{retryable}, " <>
            "error=#{inspect(reason)}"
        )

        classification

      :cancelled ->
        :cancelled

      :unknown ->
        Logger.error("Streaming request failed: #{inspect(reason)}")
        :unknown
    end
  end

  def api_error(status, body, headers, opts \\ []) when is_integer(status) do
    response_body = normalize_response_body(body)
    error_body = error_body(response_body)

    ReqLLM.Error.API.Request.exception(
      reason: error_message(error_body, status, Keyword.get(opts, :use_body_as_reason?, false)),
      status: status,
      response_body: error_body,
      headers: headers,
      provider_code: provider_code(error_body),
      kind: error_kind(error_body),
      retryable: retryable_status?(status)
    )
  end

  defp transport_classification(reason) do
    {:transport, reason, reason in @retryable_transport_reasons}
  end

  defp transport_reason(%Finch.TransportError{source: source, reason: reason}) do
    case source do
      %Mint.TransportError{reason: source_reason} -> source_reason
      _ -> reason
    end
  end

  defp normalize_response_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> body
    end
  end

  defp normalize_response_body(body), do: body

  defp error_body(body) when is_map(body) do
    case MapAccess.get(body, :error) do
      error when is_map(error) -> error
      _other -> body
    end
  end

  defp error_body([body] = original_body) when is_map(body) do
    case MapAccess.get(body, :error) do
      error when is_map(error) -> error
      _other -> original_body
    end
  end

  defp error_body(body), do: body

  defp error_message(body, status, _use_body_as_reason?) when is_map(body) do
    case MapAccess.get(body, :message) do
      message when is_binary(message) and message != "" -> message
      _other -> "HTTP #{status}"
    end
  end

  defp error_message(body, _status, true) when is_binary(body) and body != "", do: body
  defp error_message(_body, status, _use_body_as_reason?), do: "HTTP #{status}"

  defp provider_code(body) when is_map(body) do
    MapAccess.get(body, :code) || MapAccess.get(body, :type)
  end

  defp provider_code(_body), do: nil

  defp error_kind(body) when is_map(body) do
    if context_length_code?(provider_code(body)) or
         (provider_code(body) == 400 and
            context_length_message?(MapAccess.get(body, :message))) do
      :context_length_exceeded
    end
  end

  defp error_kind(_body), do: nil

  defp context_length_code?(code)
       when code in [:context_length_exceeded, "context_length_exceeded"],
       do: true

  defp context_length_code?(_code), do: false

  defp context_length_message?(message) when is_binary(message) do
    normalized_message = String.downcase(message)

    String.contains?(normalized_message, "input token count") and
      String.contains?(normalized_message, "exceeds the maximum number of tokens")
  end

  defp context_length_message?(_message), do: false

  defp retryable_status?(status) when status in [408, 409, 425, 429], do: true
  defp retryable_status?(status) when status in 500..599, do: true
  defp retryable_status?(_status), do: false

  defp boolean_or_default(value, _default) when is_boolean(value), do: value
  defp boolean_or_default(_value, default), do: default
end

defmodule ReqLLM.RetryErrorEqualityTest.OldStreamingRetry do
  @moduledoc false

  require Logger

  alias ReqLLM.RetryErrorEqualityTest.OldFailure, as: Failure

  def stream(request, finch_name, acc, callback, opts, stream_fun \\ &Finch.stream/5) do
    max_retries = Keyword.get(opts, :max_retries, 3)

    stream_opts =
      Keyword.take(opts, [:pool_timeout, :receive_timeout, :request_timeout, :pool_strategy])

    do_stream(
      %{
        request: request,
        finch_name: finch_name,
        acc: acc,
        callback: callback,
        stream_opts: stream_opts,
        stream_fun: stream_fun,
        max_retries: max_retries,
        on_retry: Keyword.get(opts, :on_retry)
      },
      0
    )
  end

  defp do_stream(
         %{
           request: request,
           finch_name: finch_name,
           acc: acc,
           callback: callback,
           stream_opts: stream_opts,
           stream_fun: stream_fun,
           max_retries: max_retries
         } = params,
         attempt
       ) do
    initial_acc = %{
      callback_acc: acc,
      data_received?: false,
      status: nil,
      headers: [],
      error_body: []
    }

    wrapped_callback = fn event, wrapped_acc -> apply_callback(event, wrapped_acc, callback) end

    started_at = System.monotonic_time()

    case stream_fun.(request, finch_name, initial_acc, wrapped_callback, stream_opts) do
      {:ok, %{status: status} = state} when is_integer(status) and status >= 400 ->
        handle_http_failure(params, attempt, :rate_limited, state, started_at)

      {:ok, %{callback_acc: callback_acc}} ->
        {:ok, callback_acc}

      {:error, reason, %{status: status} = state}
      when is_integer(status) and status >= 400 ->
        handle_http_failure(params, attempt, reason, state, started_at)

      {:error, reason, %{data_received?: false, callback_acc: callback_acc} = state}
      when attempt < max_retries ->
        maybe_retry(params, attempt, callback_acc, reason, state, started_at)

      {:error, reason, %{callback_acc: callback_acc}} ->
        {:error, reason, callback_acc}
    end
  end

  defp handle_http_failure(
         %{max_retries: max_retries} = params,
         attempt,
         reason,
         %{status: 429} = state,
         started_at
       )
       when attempt < max_retries do
    maybe_retry(params, attempt, state.callback_acc, reason, state, started_at)
  end

  defp handle_http_failure(%{callback: callback}, _attempt, _reason, state, _started_at) do
    deliver_http_failure(state, callback)
  end

  defp maybe_retry(
         %{max_retries: max_retries} = params,
         attempt,
         callback_acc,
         reason,
         state,
         started_at
       ) do
    case classify_error(reason, state) do
      {:retry, delay_ms} ->
        log_retry(reason, attempt + 1, max_retries, delay_ms, state.status)
        emit_retry(params, attempt, max_retries, delay_ms, state.status, started_at)

        if delay_ms > 0 do
          Process.sleep(delay_ms)
        end

        do_stream(params, attempt + 1)

      :no_retry ->
        {:error, reason, callback_acc}
    end
  end

  defp emit_retry(%{on_retry: nil}, _attempt, _max_retries, _delay, _status, _started_at),
    do: :ok

  defp emit_retry(%{on_retry: on_retry}, attempt, max_retries, delay, status, started_at) do
    on_retry.(%{
      attempt: attempt + 1,
      next_attempt: attempt + 2,
      max_retries: max_retries,
      delay: delay,
      duration: System.monotonic_time() - started_at,
      http_status: status
    })
  end

  defp apply_callback({:status, status}, wrapped_acc, _callback)
       when is_integer(status) and status >= 400 do
    %{wrapped_acc | status: status}
  end

  defp apply_callback({:status, status}, %{callback_acc: callback_acc} = wrapped_acc, callback) do
    new_acc = callback.({:status, status}, callback_acc)
    %{wrapped_acc | callback_acc: new_acc, status: status}
  end

  defp apply_callback(
         {:headers, headers},
         %{status: status} = wrapped_acc,
         _callback
       )
       when is_integer(status) and status >= 400 do
    %{wrapped_acc | headers: headers}
  end

  defp apply_callback({:headers, headers}, %{callback_acc: callback_acc} = wrapped_acc, callback) do
    new_acc = callback.({:headers, headers}, callback_acc)
    %{wrapped_acc | callback_acc: new_acc, headers: headers}
  end

  defp apply_callback(
         {:data, chunk},
         %{status: status, error_body: error_body} = wrapped_acc,
         _callback
       )
       when is_integer(status) and status >= 400 do
    %{wrapped_acc | error_body: [chunk | error_body]}
  end

  defp apply_callback({:data, _} = event, %{callback_acc: callback_acc} = wrapped_acc, callback) do
    %{wrapped_acc | callback_acc: callback.(event, callback_acc), data_received?: true}
  end

  defp apply_callback(:done, %{status: status} = wrapped_acc, _callback)
       when is_integer(status) and status >= 400 do
    wrapped_acc
  end

  defp apply_callback(event, %{callback_acc: callback_acc} = wrapped_acc, callback) do
    %{wrapped_acc | callback_acc: callback.(event, callback_acc)}
  end

  def classify_error(_reason, %{status: 429} = state) do
    {:retry, extract_retry_after_delay(state.headers)}
  end

  def classify_error(reason, _state) do
    case Failure.classify(reason) do
      {:transport, :pool_not_available, true} ->
        {:retry, 250}

      {:transport, _reason, true} ->
        {:retry, 0}

      _classification ->
        :no_retry
    end
  end

  def extract_retry_after_delay(headers) when is_list(headers) do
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
        1000

      value when is_binary(value) ->
        case Integer.parse(value) do
          {seconds, _} -> seconds * 1000
          :error -> 1000
        end

      value when is_integer(value) and value > 0 ->
        value * 1000

      _ ->
        1000
    end
  end

  def extract_retry_after_delay(_), do: 1000

  defp deliver_http_failure(state, callback) do
    callback_acc =
      callback.({:status, state.status}, state.callback_acc)
      |> maybe_emit_headers(callback, state.headers)

    {:error, build_http_error(state), callback_acc}
  end

  defp maybe_emit_headers(callback_acc, _callback, []), do: callback_acc

  defp maybe_emit_headers(callback_acc, callback, headers) do
    callback.({:headers, headers}, callback_acc)
  end

  defp build_http_error(state) do
    response_body =
      state.error_body
      |> Enum.reverse()
      |> IO.iodata_to_binary()

    Failure.api_error(state.status, response_body, state.headers, use_body_as_reason?: true)
  end

  defp log_retry(reason, attempt, max_retries, delay_ms, status) do
    if status == 429 do
      Logger.warning(
        "Retrying streaming request after rate limit (429), waiting #{delay_ms}ms " <>
          "(reason=#{inspect(reason)}, attempt=#{attempt}, max_retries=#{max_retries})"
      )
    else
      Logger.warning(
        "Retrying streaming request after transient transport error " <>
          "(reason=#{inspect(reason)}, attempt=#{attempt}, max_retries=#{max_retries})"
      )
    end
  end
end

defmodule ReqLLM.RetryErrorEqualityTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.RetryErrorEqualityTest.OldFailure
  alias ReqLLM.RetryErrorEqualityTest.OldStepError
  alias ReqLLM.RetryErrorEqualityTest.OldStepRetry
  alias ReqLLM.RetryErrorEqualityTest.OldStreamingRetry
  alias ReqLLM.RetryPolicy
  alias ReqLLM.Streaming.Failure

  @statuses [200, 400, 401, 403, 404, 408, 409, 413, 422, 429, 500, 502, 503, 504, 529]
  @transport_reasons [
    :timeout,
    :closed,
    :econnrefused,
    :nxdomain,
    :ehostunreach,
    :pool_not_available,
    {:tls_alert, {:handshake_failure, ~c"TLS client: handshake failure"}}
  ]
  @an_hour 3_600_000

  defp http_date(offset_seconds) do
    DateTime.utc_now()
    |> DateTime.add(offset_seconds, :second)
    |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end

  defp retry_after_variants do
    [
      absent: [],
      seconds: [{"retry-after", "2"}],
      zero: [{"retry-after", "0"}],
      negative: [{"retry-after", "-1"}],
      suffixed: [{"retry-after", "5s"}],
      decimal: [{"retry-after", "1.5"}],
      date_future: [{"retry-after", http_date(3600)}],
      date_past: [{"retry-after", http_date(-3600)}],
      invalid: [{"retry-after", "soon"}],
      empty: [{"retry-after", ""}],
      duplicated: [{"retry-after", "1"}, {"retry-after", "2"}],
      upper_case: [{"Retry-After", "3"}],
      provider_rate_limit: [
        {"x-ratelimit-reset-requests", "7s"},
        {"anthropic-ratelimit-requests-reset", "2026-12-10T00:00:00Z"}
      ]
    ]
  end

  defp error_bodies do
    [
      openai: %{
        "error" => %{
          "message" => "This model's maximum context length is exceeded",
          "type" => "invalid_request_error",
          "code" => "context_length_exceeded"
        }
      },
      openai_json:
        ~s({"error":{"message":"Rate limit reached","type":"requests","code":"rate_limit_exceeded"}}),
      anthropic: %{
        "type" => "error",
        "error" => %{"type" => "overloaded_error", "message" => "Overloaded"}
      },
      anthropic_json:
        ~s({"type":"error","error":{"type":"rate_limit_error","message":"Slow down"}}),
      google: %{
        "error" => %{
          "code" => 429,
          "message" => "Resource has been exhausted",
          "status" => "RESOURCE_EXHAUSTED"
        }
      },
      google_context: %{
        "error" => %{
          "code" => 400,
          "message" =>
            "The input token count (2000000) exceeds the maximum number of tokens allowed",
          "status" => "INVALID_ARGUMENT"
        }
      },
      google_array:
        ~s([{"error":{"code":503,"message":"The model is overloaded","status":"UNAVAILABLE"}}]),
      google_array_unmatched: [%{"status" => "UNAVAILABLE"}],
      bedrock: %{"message" => "Too many requests, please wait before trying again."},
      bedrock_capital: %{"Message" => "Rate exceeded", "__type" => "ThrottlingException"},
      bedrock_json: ~s({"message":"The security token included in the request is invalid."}),
      detail: %{"detail" => "Not authenticated"},
      details: %{"details" => "Quota exhausted"},
      error_description: %{"error" => "invalid_grant", "error_description" => "Bad token"},
      error_string: %{"error" => "model not found"},
      atom_keys: %{error: %{message: "atom keyed", code: "context_length_exceeded"}},
      empty_message: %{"error" => %{"message" => ""}},
      plain_text: "Service Unavailable",
      html: "<html><body><h1>502 Bad Gateway</h1></body></html>",
      empty: "",
      invalid_json: ~s({"error": {"message": "truncated),
      nil_body: nil,
      list_body: [1, 2, 3],
      integer_body: 42
    ]
  end

  defp normalize_delay({:delay, delay}) when abs(delay - @an_hour) < 5_000,
    do: {:delay, :about_an_hour}

  defp normalize_delay({:retry, delay}) when abs(delay - @an_hour) < 5_000,
    do: {:retry, :about_an_hour}

  defp normalize_delay(other), do: other

  defp comparable_error(%{__exception__: true} = error) do
    error
    |> Map.from_struct()
    |> Map.drop([:stacktrace])
    |> Map.new(fn {key, value} -> {key, comparable_error(value)} end)
    |> Map.put(:__struct__, error.__struct__)
    |> Map.put(:message, Exception.message(error))
  end

  defp comparable_error({left, right}), do: {comparable_error(left), comparable_error(right)}

  defp comparable_error({:error, reason, acc}),
    do: {:error, comparable_error(reason), comparable_error(acc)}

  defp comparable_error(list) when is_list(list), do: Enum.map(list, &comparable_error/1)
  defp comparable_error(other), do: other

  defp strip_log(log) do
    log
    |> String.split("\n", trim: true)
    |> Enum.map(&Regex.replace(~r/\d{2}:\d{2}:\d{2}\.\d{3}\s*/, &1, ""))
  end

  defp safely(fun) do
    fun.()
  rescue
    exception -> {:raised, exception.__struct__}
  end

  describe "buffered retry decision" do
    setup do
      conversation_id = "retry-equality-#{System.unique_integer([:positive])}"
      handler_id = {__MODULE__, self(), make_ref()}
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:req_llm, :request, :retry],
          fn _event, measurements, metadata, pid ->
            if get_in(metadata, [:request_options, :conversation_id]) == conversation_id do
              send(pid, {:retry_telemetry, Map.delete(measurements, :system_time), metadata})
            end
          end,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      context =
        ReqLLM.Telemetry.new_context(
          %LLMDB.Model{provider: :test, id: "retry-model"},
          telemetry: [conversation_id: conversation_id]
        )

      %{context: context}
    end

    defp buffered_errors do
      status_errors =
        for status <- @statuses,
            {name, headers} <- retry_after_variants(),
            error <- [
              Req.Response.new(status: status, headers: headers),
              %ReqLLM.Error.API.Request{status: status, headers: headers},
              %ReqLLM.Error.API.Request{status: status, headers: Map.new(headers)},
              %ReqLLM.Error.API.Request{status: status, headers: nil}
            ] do
          {name, error}
        end

      transport_errors =
        for reason <- @transport_reasons,
            error <- [
              %Req.TransportError{reason: reason},
              %Mint.TransportError{reason: reason},
              %ReqLLM.Error.API.Request{cause: %Req.TransportError{reason: reason}},
              %ReqLLM.Error.API.Request{cause: %Mint.TransportError{reason: reason}},
              %ReqLLM.Error.API.Request{
                cause: %Finch.TransportError{reason: reason, source: nil}
              },
              %ReqLLM.Error.API.Request{cause: %Finch.Error{reason: reason}}
            ] do
          {:transport, error}
        end

      others = [
        {:other, %RuntimeError{message: "boom"}},
        {:other, %ReqLLM.Error.API.Response{status: 503, reason: "wrapped"}},
        {:other, %ReqLLM.Error.API.Request{status: nil, cause: nil}}
      ]

      status_errors ++ transport_errors ++ others
    end

    defp buffered_request(context, attempt, max_retries, retry_statuses) do
      request =
        Req.new(url: "https://example.invalid")
        |> Req.Request.put_private(:req_retry_count, attempt)
        |> ReqLLM.Telemetry.put_request_context(context)

      request =
        case max_retries do
          :unset -> request
          value -> Req.Request.merge_options(request, max_retries: value)
        end

      case retry_statuses do
        :unset -> request
        statuses -> Req.Request.put_private(request, :req_llm_retry_statuses, statuses)
      end
    end

    defp observe_buffered(fun) do
      :rand.seed(:exsss, {7, 11, 13})
      result = normalize_delay(fun.())
      next_draw = :rand.uniform()

      telemetry =
        Stream.repeatedly(fn ->
          receive do
            {:retry_telemetry, measurements, metadata} ->
              {measurements,
               update_in(metadata, [:retry, :delay], &elem(normalize_delay({:delay, &1}), 1))}
          after
            0 -> :none
          end
        end)
        |> Enum.take_while(&(&1 != :none))

      {result, next_draw, telemetry}
    end

    test "Step.Retry.should_retry?/2 equals the old step for every case", %{context: context} do
      cases =
        for {_name, error} <- buffered_errors(),
            max_retries <- [:unset, 0, 1, 3],
            attempt <- 0..4,
            retry_statuses <- [:unset, [], [429, 529], [500, 503]] do
          request = buffered_request(context, attempt, max_retries, retry_statuses)
          old = observe_buffered(fn -> OldStepRetry.should_retry?(request, error) end)
          new = observe_buffered(fn -> ReqLLM.Step.Retry.should_retry?(request, error) end)
          assert new == old, "#{inspect(error)} attempt=#{attempt} max=#{inspect(max_retries)}"
          old
        end

      assert length(cases) == 66_000
      assert Enum.any?(cases, &match?({{:delay, d}, _, [_]} when d > 0, &1))
      assert Enum.any?(cases, &match?({{:delay, :about_an_hour}, _, _}, &1))
      assert Enum.any?(cases, &match?({false, _, []}, &1))
    end

    test "the buffered policy draws one random value only when it backs off" do
      for status <- @statuses,
          {_name, headers} <- retry_after_variants(),
          attempt <- 0..4 do
        response = Req.Response.new(status: status, headers: headers)
        counter = :counters.new(1, [])

        random = fn ->
          :counters.add(counter, 1, 1)
          0.5
        end

        decision = RetryPolicy.decide(:buffered, attempt, response, response, random: random)
        draws = :counters.get(counter, 1)

        case decision do
          {:retry, delay} when draws == 1 ->
            assert delay == trunc(Integer.pow(2, attempt) * 1000 * 0.95)

          {:retry, _delay} ->
            assert draws == 0

          :halt ->
            assert draws == 0
        end
      end
    end
  end

  describe "streamed retry decision" do
    defp stream_reasons do
      Enum.flat_map(@transport_reasons, fn reason ->
        [
          reason,
          %Mint.TransportError{reason: reason},
          %Req.TransportError{reason: reason},
          %Finch.Error{reason: reason},
          %Finch.TransportError{reason: :other, source: %Mint.TransportError{reason: reason}},
          {:error, %Mint.TransportError{reason: reason}},
          {:exit, %Mint.TransportError{reason: reason}},
          %ReqLLM.Error.API.Request{cause: %Mint.TransportError{reason: reason}}
        ]
      end) ++
        [
          :cancelled,
          :rate_limited,
          %ReqLLM.Error.API.Request{status: 503},
          %RuntimeError{message: "boom"}
        ]
    end

    defp stream_headers do
      Keyword.values(retry_after_variants()) ++
        [
          [{"retry-after", ["4"]}],
          [{"retry-after", 5}],
          [{"retry-after", 0}],
          [{~c"retry-after", "6"}],
          [{:atom, "7"}],
          %{"retry-after" => "8"},
          nil
        ]
    end

    test "RetryPolicy.decide(:stream, ...) equals the old classification" do
      cases =
        for reason <- stream_reasons(),
            status <- [nil | @statuses],
            headers <- stream_headers() do
          state = %{status: status, headers: headers}

          old =
            safely(fn ->
              case OldStreamingRetry.classify_error(reason, state) do
                :no_retry -> :halt
                decision -> decision
              end
            end)

          new =
            safely(fn ->
              RetryPolicy.decide(:stream, 0, reason, headers, status: status, max_retries: 3)
            end)

          expected =
            cond do
              status == 429 -> old
              is_integer(status) and status >= 400 -> :halt
              true -> old
            end

          assert normalize_delay(new) == normalize_delay(expected),
                 "#{inspect(reason)} status=#{inspect(status)} headers=#{inspect(headers)}"

          new
        end

      assert length(cases) == 60 * 16 * 20
      assert {:raised, FunctionClauseError} in cases
    end

    test "RetryPolicy.decide(:stream, ...) halts once the attempt budget is spent" do
      for attempt <- 0..5, max_retries <- [0, 1, 3], status <- [nil, 429] do
        decision =
          RetryPolicy.decide(:stream, attempt, %Mint.TransportError{reason: :closed}, [],
            status: status,
            max_retries: max_retries
          )

        if attempt < max_retries do
          assert match?({:retry, _}, decision)
        else
          assert decision == :halt
        end
      end
    end

    defp script_attempt({:status, status, headers, body}) do
      {[{:status, status}, {:headers, headers}, {:data, body}, :done], :ok}
    end

    defp script_attempt({:status_error, status, headers, body, reason}) do
      {[{:status, status}, {:headers, headers}, {:data, body}], {:error, reason}}
    end

    defp script_attempt({:transport, reason}), do: {[], {:error, reason}}

    defp script_attempt({:transport_after_headers, reason}) do
      {[{:status, 200}, {:headers, [{"content-type", "text/event-stream"}]}], {:error, reason}}
    end

    defp script_attempt({:transport_after_data, reason}) do
      {[{:status, 200}, {:headers, []}, {:data, "data: partial\n\n"}], {:error, reason}}
    end

    defp script_attempt(:success) do
      {[{:status, 200}, {:headers, []}, {:data, "data: ok\n\n"}, :done], :ok}
    end

    defp run_stream(module, attempts, opts) do
      parent = self()
      key = {__MODULE__, :attempt}
      Process.put(key, 0)

      stream_fun = fn _request, _finch_name, acc, callback, _stream_opts ->
        attempt = Process.get(key)
        Process.put(key, attempt + 1)
        {events, terminal} = script_attempt(Enum.at(attempts, attempt, List.last(attempts)))
        acc = Enum.reduce(events, acc, &callback.(&1, &2))

        case terminal do
          :ok -> {:ok, acc}
          {:error, reason} -> {:error, reason, acc}
        end
      end

      on_retry = fn event ->
        true = is_integer(event.duration)
        send(parent, {:on_retry, Map.delete(event, :duration)})
      end

      {result, log} =
        with_log(fn ->
          module.stream(
            Finch.build(:post, "https://example.com/stream"),
            ReqLLM.Finch,
            [],
            fn event, acc -> [event | acc] end,
            Keyword.put(opts, :on_retry, on_retry),
            stream_fun
          )
        end)

      retries =
        Stream.repeatedly(fn ->
          receive do
            {:on_retry, event} -> event
          after
            0 -> :none
          end
        end)
        |> Enum.take_while(&(&1 != :none))

      {comparable_error(result), strip_log(log), Process.get(key), retries}
    end

    defp quick_stream_scenarios do
      bodies = error_bodies() |> Keyword.values() |> Enum.filter(&is_binary/1)

      status_scenarios =
        for status <- @statuses -- [200, 429],
            body <- bodies,
            max_retries <- [0, 2] do
          {[{:status, status, [{"x-request-id", "abc"}], body}], max_retries}
        end

      rate_limited =
        for {_name, headers} <- [
              zero: [{"retry-after", "0"}],
              negative: [{"retry-after", "-1"}]
            ],
            body <- bodies,
            max_retries <- [0, 1, 2],
            follow_up <- [:success, :repeat] do
          first = {:status, 429, headers, body}
          attempts = if follow_up == :repeat, do: [first], else: [first, :success]
          {attempts, max_retries}
        end

      status_errors =
        for status <- [429, 503],
            reason <- [:closed, %Mint.TransportError{reason: :timeout}],
            max_retries <- [0, 1] do
          {[{:status_error, status, [{"retry-after", "0"}], "{}", reason}], max_retries}
        end

      transport =
        for reason <- stream_reasons() -- [:pool_not_available],
            shape <- [:transport, :transport_after_headers, :transport_after_data],
            pool_free?(reason),
            max_retries <- [0, 1, 3],
            follow_up <- [:success, :repeat] do
          first = {shape, reason}
          attempts = if follow_up == :repeat, do: [first], else: [first, :success]
          {attempts, max_retries}
        end

      success = [{[:success], 0}, {[:success], 3}]

      status_scenarios ++ rate_limited ++ status_errors ++ transport ++ success
    end

    defp pool_free?(reason), do: not String.contains?(inspect(reason), "pool_not_available")

    test "Streaming.Retry.stream/6 equals the old stream for every zero-delay scenario" do
      scenarios = quick_stream_scenarios()

      for {attempts, max_retries} <- scenarios do
        opts = [max_retries: max_retries, receive_timeout: 1_000]
        old = run_stream(OldStreamingRetry, attempts, opts)
        new = run_stream(ReqLLM.Streaming.Retry, attempts, opts)
        assert new == old, "#{inspect(attempts)} max_retries=#{max_retries}"
      end

      assert length(scenarios) == 1_250
    end

    test "Streaming.Retry.stream/6 equals the old stream for each delayed retry" do
      scenarios = [
        [{:status, 429, [], "{}"}, :success],
        [{:status, 429, [{"retry-after", "1"}], "{}"}, :success],
        [{:status, 429, [{"retry-after", http_date(3600)}], "{}"}, :success],
        [{:status, 429, [{"retry-after", "soon"}], "{}"}, :success],
        [{:transport, :pool_not_available}, :success],
        [{:transport, %Mint.TransportError{reason: :pool_not_available}}]
      ]

      for attempts <- scenarios do
        opts = [max_retries: 1]
        old = run_stream(OldStreamingRetry, attempts, opts)
        new = run_stream(ReqLLM.Streaming.Retry, attempts, opts)
        assert new == old, inspect(attempts)
      end
    end
  end

  describe "HTTP error mapping" do
    defp request_bodies, do: [nil, ~s({"model":"m"})]

    test "Step.Error.handle/1 maps responses like the old step" do
      cases =
        for status <- @statuses,
            {_name, body} <- error_bodies(),
            headers <- [[], [{"retry-after", "2"}]],
            request_body <- request_bodies() do
          request = Req.new(url: "https://example.invalid", body: request_body)
          response = Req.Response.new(status: status, headers: headers, body: body)

          {old, old_log} = with_log(fn -> OldStepError.handle({request, response}) end)
          {new, new_log} = with_log(fn -> ReqLLM.Step.Error.handle({request, response}) end)

          assert comparable_error(new) == comparable_error(old)
          assert strip_log(new_log) == strip_log(old_log)
          old
        end

      assert length(cases) == 15 * 24 * 2 * 2
    end

    test "Step.Error.handle/1 maps exceptions like the old step" do
      response_errors =
        for status <- @statuses,
            {_name, body} <- error_bodies(),
            headers <- [nil, %{"retry-after" => ["2"]}] do
          ReqLLM.Error.API.Response.exception(
            reason: "Provider API error",
            status: status,
            response_body: body,
            headers: headers
          )
        end

      other_errors = [
        ReqLLM.Error.API.Request.exception(
          reason: "kept",
          status: 429,
          response_body: %{"error" => "x"},
          provider_code: "rate_limit",
          retryable: true
        ),
        ReqLLM.Error.API.Request.exception(reason: "kept", request_body: "original"),
        %RuntimeError{message: "boom"},
        %Req.TransportError{reason: :closed},
        %Mint.TransportError{reason: :timeout}
      ]

      cases =
        for exception <- response_errors ++ other_errors,
            request_body <- request_bodies() do
          request = Req.new(url: "https://example.invalid", body: request_body)

          {old, old_log} = with_log(fn -> OldStepError.handle({request, exception}) end)
          {new, new_log} = with_log(fn -> ReqLLM.Step.Error.handle({request, exception}) end)

          assert comparable_error(new) == comparable_error(old)
          assert strip_log(new_log) == strip_log(old_log)
          old
        end

      assert length(cases) == (15 * 24 * 2 + 5) * 2
    end

    test "Failure.api_error/4 maps streamed failures like the old module" do
      cases =
        for status <- @statuses,
            {_name, body} <- error_bodies(),
            headers <- [[], [{"retry-after", "2"}]],
            opts <- [:none, [], [use_body_as_reason?: true], [use_body_as_reason?: false]] do
          {old, new} =
            case opts do
              :none ->
                {OldFailure.api_error(status, body, headers),
                 Failure.api_error(status, body, headers)}

              opts ->
                {OldFailure.api_error(status, body, headers, opts),
                 Failure.api_error(status, body, headers, opts)}
            end

          assert comparable_error(new) == comparable_error(old)
          old
        end

      assert length(cases) == 15 * 24 * 2 * 4
    end

    test "Failure.classify/1 and Failure.log/1 match the old module" do
      reasons =
        stream_reasons() ++
          for status <- @statuses,
              {_name, body} <- error_bodies(),
              retryable <- [nil, true, false] do
            %ReqLLM.Error.API.Request{status: status, response_body: body, retryable: retryable}
          end

      for reason <- reasons do
        assert Failure.classify(reason) == OldFailure.classify(reason)
        {old, old_log} = with_log(fn -> OldFailure.log(reason) end)
        {new, new_log} = with_log(fn -> Failure.log(reason) end)
        assert new == old
        assert strip_log(new_log) == strip_log(old_log)
      end

      assert length(reasons) == 60 + 15 * 24 * 3
    end
  end
end

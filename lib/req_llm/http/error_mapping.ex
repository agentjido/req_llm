defmodule ReqLLM.HTTP.ErrorMapping do
  @moduledoc false

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Error.API.Timeout, as: TimeoutError
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTP.RetryPolicy
  alias ReqLLM.MapAccess

  require Logger
  require ReqLLM.Debug, as: Debug

  @type source :: :buffered | :stream | :operation
  @type api_error :: Exception.t()
  @type api_response_error :: Exception.t()
  @type classification ::
          {:api, non_neg_integer(), term() | nil, boolean()}
          | {:transport, term(), boolean()}
          | :cancelled
          | :unknown

  @buffered_messages %{
    400 => "Bad Request - Invalid parameters or malformed request",
    401 => "Unauthorized - Invalid or missing API key",
    403 => "Forbidden - Insufficient permissions or quota exceeded",
    404 => "Not Found - Endpoint or resource not found",
    429 => "Rate Limited - Too many requests"
  }

  @doc """
  Maps an HTTP error status, its headers and body to a `ReqLLM.Error.API.Request`.

  Headers are normalized to Finch lowercase tuple lists `[{lowercase_key, value}]`.
  """
  @spec from_response(source(), term(), term(), term(), keyword()) :: api_error()
  def from_response(source, status, headers, body, context \\ [])

  def from_response(:buffered, status, headers, body, context) do
    RequestError.exception(
      reason: buffered_reason(status, body),
      status: status,
      response_body: body,
      request_body: Keyword.get(context, :request_body),
      cause: nil,
      headers: Request.normalize_headers(headers)
    )
  end

  def from_response(:stream, status, headers, body, context) do
    error_body = body |> normalize_response_body() |> error_body()

    RequestError.exception(
      reason:
        stream_reason(error_body, status, Keyword.get(context, :use_body_as_reason?, false)),
      status: status,
      response_body: error_body,
      headers: Request.normalize_headers(headers),
      provider_code: provider_code(error_body),
      kind: error_kind(error_body),
      retryable: retryable_status?(status)
    )
  end

  def from_response(:operation, status, _headers, body, context) do
    RequestError.exception(
      reason: "HTTP #{status}: #{Keyword.fetch!(context, :failure)}",
      status: status,
      response_body: body,
      headers: []
    )
  end

  @doc """
  Maps a non-2xx `ReqLLM.HTTP.Response` and its originating `ReqLLM.HTTP.Request`
  to a `ReqLLM.Error.API.Request`.
  """
  @spec from_http_response(Request.t(), Response.t()) :: api_error()
  def from_http_response(%Request{} = request, %Response{} = response) do
    from_response(
      :buffered,
      response.status,
      response.headers,
      response.body,
      request_body: request.body
    )
  end

  @doc """
  Normalizes transport, response, or timeout exceptions into ReqLLM API errors.

  Preserves `ReqLLM.Error.API.Timeout` untouched and normalizes headers on
  `ReqLLM.Error.API.Request` to `[{lowercase_key, value}]`.
  """
  @spec from_exception(Exception.t(), keyword()) :: Exception.t()
  def from_exception(exception, opts \\ [])

  def from_exception(%TimeoutError{} = exception, _opts), do: exception

  def from_exception(%ResponseError{} = exception, opts) do
    extracted_message = api_message(exception.response_body)

    reason =
      if is_binary(extracted_message) and extracted_message != "" do
        "#{Exception.message(exception)}: #{extracted_message}"
      else
        Exception.message(exception)
      end

    Debug.dbug(
      fn ->
        "Provider API error response (#{exception.status}): #{inspect(exception.response_body)}"
      end,
      component: :error
    )

    RequestError.exception(
      reason: reason,
      status: exception.status,
      response_body: exception.response_body,
      request_body: Keyword.get(opts, :request_body),
      cause: exception,
      headers: Request.normalize_headers(exception.headers)
    )
  end

  def from_exception(%RequestError{} = exception, opts) do
    RequestError.exception(
      reason: exception.reason,
      status: exception.status,
      response_body: exception.response_body,
      request_body: exception.request_body || Keyword.get(opts, :request_body),
      cause: exception.cause,
      headers: Request.normalize_headers(exception.headers),
      provider_code: exception.provider_code,
      kind: exception.kind,
      retryable: exception.retryable
    )
  end

  def from_exception(exception, opts) when is_exception(exception) do
    RequestError.exception(
      reason: Exception.message(exception),
      status: nil,
      response_body: nil,
      request_body: Keyword.get(opts, :request_body),
      cause: exception,
      headers: []
    )
  end

  @doc """
  Builds a `ReqLLM.Error.API.Response` with the given reason, status, response
  body, and optional extra fields (`:headers`).
  """
  @spec api_response(term()) :: api_response_error()
  @spec api_response(term(), term()) :: api_response_error()
  @spec api_response(term(), term(), term()) :: api_response_error()
  @spec api_response(term(), term(), term(), keyword()) :: api_response_error()
  def api_response(reason, status \\ nil, response_body \\ nil, opts \\ [])
      when is_list(opts) do
    normalized_headers =
      case Keyword.fetch(opts, :headers) do
        {:ok, nil} -> nil
        {:ok, headers} -> Request.normalize_headers(headers)
        :error -> nil
      end

    fields =
      [reason: reason, status: status, response_body: response_body]
      |> maybe_put_field(:headers, normalized_headers)

    ResponseError.exception(fields)
  end

  @doc """
  Classifies a failure reason into an API error, transport error, cancellation, or unknown.
  """
  @spec classify(term()) :: classification()
  def classify(%RequestError{status: status} = error) when is_integer(status) do
    code = error.provider_code || provider_code(error.response_body)

    retryable =
      if is_boolean(error.retryable), do: error.retryable, else: retryable_status?(status)

    {:api, status, code, retryable}
  end

  def classify(%RequestError{cause: cause}) when not is_nil(cause), do: classify(cause)

  def classify(%Finch.TransportError{source: %Mint.TransportError{reason: reason}}),
    do: transport_failure(reason)

  def classify(%{__struct__: module, reason: reason})
      when module in [Mint.TransportError, Finch.TransportError, Finch.Error],
      do: transport_failure(reason)

  def classify(reason) when reason in [:cancelled, :canceled], do: :cancelled

  def classify({wrapper, reason})
      when wrapper in [:error, :exit, :throw, :shutdown, :http_task_failed] do
    classify(reason)
  end

  def classify(_reason), do: :unknown

  @spec log_stream_failure(term()) :: classification()
  def log_stream_failure(reason) do
    case classify(reason) do
      {:api, status, provider_code, retryable} = classification ->
        Logger.warning(
          "Streaming provider/API request failed: " <>
            "status=#{status}, provider_code=#{inspect(provider_code)}, " <>
            "retryable=#{retryable}, reason=#{inspect(reason)}"
        )

        classification

      {:transport, transport_reason, retryable} = classification ->
        Logger.error(
          "Finch streaming transport failed: " <>
            "reason=#{inspect(transport_reason)}, retryable=#{retryable}, " <>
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

  defp transport_failure(reason) do
    {:transport, reason, RetryPolicy.retryable_transport?(:stream, reason)}
  end

  @spec api_message(any()) :: String.t() | nil
  defp api_message(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> api_message(decoded)
      {:error, _} -> nil
    end
  end

  defp api_message(%{"error" => %{"message" => message}}) when is_binary(message), do: message
  defp api_message(%{"error" => message}) when is_binary(message), do: message
  defp api_message(%{"message" => message}) when is_binary(message), do: message
  defp api_message(%{"detail" => message}) when is_binary(message), do: message
  defp api_message(%{"details" => message}) when is_binary(message), do: message
  defp api_message(%{"error_description" => message}) when is_binary(message), do: message
  defp api_message(_), do: nil

  @spec provider_code(term()) :: term()
  defp provider_code(body) when is_map(body) do
    MapAccess.get(body, :code) || MapAccess.get(body, :type)
  end

  defp provider_code(_body), do: nil

  @spec retryable_status?(term()) :: boolean()
  defp retryable_status?(status) when status in [408, 409, 425, 429], do: true
  defp retryable_status?(status) when status in 500..599, do: true
  defp retryable_status?(_status), do: false

  defp buffered_reason(status, body) do
    extracted = api_message(body)

    cond do
      extracted -> extracted
      status >= 500 -> "Server Error - Internal API error"
      true -> Map.get(@buffered_messages, status, "HTTP Error #{status}")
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

  defp stream_reason(body, status, _use_body_as_reason?) when is_map(body) do
    case MapAccess.get(body, :message) do
      message when is_binary(message) and message != "" -> message
      _other -> "HTTP #{status}"
    end
  end

  defp stream_reason(body, _status, true) when is_binary(body) and body != "", do: body
  defp stream_reason(_body, status, _use_body_as_reason?), do: "HTTP #{status}"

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

  defp maybe_put_field(fields, _key, nil), do: fields
  defp maybe_put_field(fields, key, value), do: Keyword.put(fields, key, value)
end

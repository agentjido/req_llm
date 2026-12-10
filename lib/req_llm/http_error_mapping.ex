defmodule ReqLLM.HTTPErrorMapping do
  @moduledoc false

  alias ReqLLM.MapAccess

  @type source :: :buffered | :stream | :operation
  @type api_error :: %ReqLLM.Error.API.Request{}
  @type api_response_error :: %ReqLLM.Error.API.Response{}

  @buffered_messages %{
    400 => "Bad Request - Invalid parameters or malformed request",
    401 => "Unauthorized - Invalid or missing API key",
    403 => "Forbidden - Insufficient permissions or quota exceeded",
    404 => "Not Found - Endpoint or resource not found",
    429 => "Rate Limited - Too many requests"
  }

  @doc """
  Maps an HTTP error status, its headers and body to a `ReqLLM.Error.API.Request`.

  Context:

    * `:request_body` - the `:buffered` request body
    * `:use_body_as_reason?` - on the `:stream` path, a non-empty plain-text
      body becomes the reason, defaults to `false`
    * `:failure` - on the `:operation` path, the text after `"HTTP <status>: "`
      in the reason; the `:operation` path keeps the body as given and ignores
      the headers
  """
  @spec from_response(source(), term(), term(), term(), keyword()) :: api_error()
  def from_response(:buffered, status, headers, body, context) do
    ReqLLM.Error.API.Request.exception(
      reason: buffered_reason(status, body),
      status: status,
      response_body: body,
      request_body: Keyword.get(context, :request_body),
      cause: nil,
      headers: headers
    )
  end

  def from_response(:stream, status, headers, body, context) do
    response_body = normalize_response_body(body)
    error_body = error_body(response_body)

    ReqLLM.Error.API.Request.exception(
      reason:
        stream_reason(error_body, status, Keyword.get(context, :use_body_as_reason?, false)),
      status: status,
      response_body: error_body,
      headers: headers,
      provider_code: provider_code(error_body),
      kind: error_kind(error_body),
      retryable: retryable_status?(status)
    )
  end

  def from_response(:operation, status, _headers, body, context) do
    ReqLLM.Error.API.Request.exception(
      reason: "HTTP #{status}: #{Keyword.fetch!(context, :failure)}",
      status: status,
      response_body: body
    )
  end

  @doc """
  Builds a `ReqLLM.Error.API.Response` with the given reason, status, response
  body, and optional extra fields (`:headers`).
  """
  @spec api_response(term(), term(), term(), keyword()) :: api_response_error()
  def api_response(reason, status \\ nil, response_body \\ nil, opts \\ [])
      when is_list(opts) do
    fields =
      [reason: reason, status: status, response_body: response_body]
      |> maybe_put_field(:headers, Keyword.get(opts, :headers))

    ReqLLM.Error.API.Response.exception(fields)
  end

  @doc """
  The provider message in an error body, read the way the `:buffered` path reads it.
  """
  @spec api_message(any()) :: String.t() | nil
  def api_message(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> api_message(decoded)
      {:error, _} -> nil
    end
  end

  def api_message(%{"error" => %{"message" => message}}) when is_binary(message), do: message
  def api_message(%{"error" => message}) when is_binary(message), do: message
  def api_message(%{"message" => message}) when is_binary(message), do: message
  def api_message(%{"detail" => message}) when is_binary(message), do: message
  def api_message(%{"details" => message}) when is_binary(message), do: message
  def api_message(%{"error_description" => message}) when is_binary(message), do: message
  def api_message(_), do: nil

  @doc """
  The provider error code in a decoded `:stream` error body.
  """
  @spec provider_code(term()) :: term()
  def provider_code(body) when is_map(body) do
    MapAccess.get(body, :code) || MapAccess.get(body, :type)
  end

  def provider_code(_body), do: nil

  @doc """
  Whether the `:stream` path marks an HTTP status as retryable on the error struct.
  """
  @spec retryable_status?(term()) :: boolean()
  def retryable_status?(status) when status in [408, 409, 425, 429], do: true
  def retryable_status?(status) when status in 500..599, do: true
  def retryable_status?(_status), do: false

  defp buffered_reason(status, body) do
    api_message = api_message(body)

    cond do
      api_message -> api_message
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

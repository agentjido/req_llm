defmodule ReqLLM.Streaming.Failure do
  @moduledoc false

  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.RetryPolicy

  require Logger

  @type classification ::
          {:api, non_neg_integer(), term() | nil, boolean()}
          | {:transport, term(), boolean()}
          | :cancelled
          | :unknown
  @type api_error :: %ReqLLM.Error.API.Request{}

  @spec classify(term()) :: classification()
  def classify(%ReqLLM.Error.API.Request{status: status} = error) when is_integer(status) do
    provider_code = error.provider_code || HTTPErrorMapping.provider_code(error.response_body)
    retryable = boolean_or_default(error.retryable, HTTPErrorMapping.retryable_status?(status))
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

  @spec log(term()) :: classification()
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

  @spec api_error(non_neg_integer(), term(), list(), keyword()) :: api_error()
  def api_error(status, body, headers, opts \\ []) when is_integer(status) do
    HTTPErrorMapping.from_response(:stream, status, headers, body, opts)
  end

  defp transport_classification(reason) do
    {:transport, reason, RetryPolicy.retryable_transport?(:stream, reason)}
  end

  defp transport_reason(%Finch.TransportError{source: source, reason: reason}) do
    case source do
      %Mint.TransportError{reason: source_reason} -> source_reason
      _ -> reason
    end
  end

  defp boolean_or_default(value, _default) when is_boolean(value), do: value
  defp boolean_or_default(_value, default), do: default
end

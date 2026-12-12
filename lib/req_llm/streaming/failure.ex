defmodule ReqLLM.Streaming.Failure do
  @moduledoc false

  alias ReqLLM.HTTPErrorMapping

  require Logger

  @type classification :: HTTPErrorMapping.classification()
  @type api_error :: HTTPErrorMapping.api_error()

  @spec classify(term()) :: classification()
  defdelegate classify(reason), to: HTTPErrorMapping

  @spec log(term()) :: classification()
  def log(reason) do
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

  @spec api_error(non_neg_integer(), term(), list(), keyword()) :: api_error()
  def api_error(status, body, headers, opts \\ []) when is_integer(status) do
    HTTPErrorMapping.from_response(:stream, status, headers, body, opts)
  end
end

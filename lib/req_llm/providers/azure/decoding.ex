defmodule ReqLLM.Providers.Azure.Decoding do
  @moduledoc false

  alias ReqLLM.Evaluation.Codec

  @spec decode_evaluation_response(Req.Request.t(), Req.Response.t()) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def decode_evaluation_response(request, response) do
    body = ReqLLM.Provider.Utils.ensure_parsed_body(response.body)

    case Codec.decode_response(body, :azure) do
      {:ok, result} ->
        {request, %{response | body: result}}

      :error ->
        {request,
         ReqLLM.Error.API.Response.exception(
           reason: "Invalid Azure evaluation response",
           status: response.status,
           response_body: body
         )}
    end
  end

  @spec extract_error_message(term()) :: String.t()
  def extract_error_message(body) when is_map(body) do
    case body do
      %{"error" => %{"message" => message, "type" => type, "code" => code}} ->
        "#{type} (#{code}): #{message}"

      %{"error" => %{"message" => message, "code" => code}} ->
        "(#{code}): #{message}"

      %{"error" => %{"message" => message}} ->
        message

      %{"error" => error} when is_binary(error) ->
        error

      %{"message" => message} ->
        message

      _ ->
        "Azure API error: #{inspect(body)}"
    end
  end

  def extract_error_message(body) when is_binary(body), do: body

  def extract_error_message(_body), do: "Azure API error"
end

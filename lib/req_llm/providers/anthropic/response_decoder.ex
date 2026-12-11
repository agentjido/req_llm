defmodule ReqLLM.Providers.Anthropic.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]
  import ReqLLM.Providers.Anthropic.StructuredOutput, only: [extract_and_set_object: 2]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, term()} | {:error, Exception.t()}
  def decode_response(%Request{} = request, %HTTPResponse{status: status} = response)
      when status in 200..299 do
    decode_anthropic_response(request, response)
  end

  def decode_response(%Request{} = _request, %HTTPResponse{status: status} = response) do
    decode_error_response(response, status)
  end

  defp decode_error_response(resp, status) do
    reason =
      try do
        case Jason.decode(resp.body) do
          {:ok, %{"error" => %{"message" => message}}} -> message
          {:ok, %{"error" => %{"type" => error_type}}} -> "#{error_type}"
          _ -> "Anthropic API error"
        end
      rescue
        _ -> "Anthropic API error"
      end

    headers = HTTPResponse.take_headers(resp, ["retry-after"])
    {:error, ReqLLM.HTTPErrorMapping.api_response(reason, status, resp.body, headers: headers)}
  end

  defp decode_anthropic_response(req, resp) do
    operation = Request.get_private(req, :operation) || Request.get_option(req, :operation)
    model = resolve_model(req)
    body = ensure_parsed_body(resp.body)

    case ReqLLM.Providers.Anthropic.Response.decode_response(body, model) do
      {:ok, response} ->
        final_response =
          case operation do
            :object ->
              extract_and_set_object(response, response_extract_opts(req))

            _ ->
              response
          end

        {:ok, merge_response_with_context(req, final_response)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_model(req) do
    case Request.get_private(req, :model) || Request.get_private(req, :req_llm_model) do
      %LLMDB.Model{} = stored_model ->
        stored_model

      _other ->
        model_name = Request.get_option(req, :model) || "unknown"
        %LLMDB.Model{id: model_name, provider: :anthropic}
    end
  end

  defp response_extract_opts(req) do
    Request.get_private(req, :options) || Map.to_list(req.options)
  end

  defp merge_response_with_context(req, response) do
    context =
      Request.get_private(req, :context) ||
        Request.get_option(req, :context) ||
        %ReqLLM.Context{messages: []}

    ReqLLM.Context.merge_response(context, response)
  end
end

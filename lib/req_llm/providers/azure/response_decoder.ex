defmodule ReqLLM.Providers.Azure.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [call_formatter: 3, effective_model_id: 1, get_formatter: 2]

  alias ReqLLM.Evaluation.Codec

  def decode_response(
        {%Req.Request{options: %{operation: :evaluate}} = request, %{status: status} = response}
      )
      when status in 200..299 do
    decode_evaluation_response(request, response)
  end

  def decode_response(
        {%Req.Request{
           private: %{
             req_llm_model: %LLMDB.Model{capabilities: %{evaluate: true, chat: false}}
           }
         } = request, %{status: status} = response}
      )
      when status in 200..299 do
    decode_evaluation_response(request, response)
  end

  def decode_response(
        {%Req.Request{options: %{operation: :image}} = request, %{status: status} = response}
      )
      when status in 200..299 do
    ReqLLM.Images.OpenAICompatible.decode_response({request, response})
  end

  def decode_response({request, %{status: status} = response}) when status in 200..299 do
    # Embedding responses should return raw body, not parsed ReqLLM.Response
    if request.options[:operation] == :embedding do
      {request, response}
    else
      model = Req.Request.get_private(request, :model)
      model_id = effective_model_id(model)
      formatter = Req.Request.get_private(request, :formatter) || get_formatter(model_id, model)

      opts =
        []
        |> then(
          &if request.options[:operation],
            do: Keyword.put(&1, :operation, request.options[:operation]),
            else: &1
        )
        |> then(
          &if request.options[:context],
            do: Keyword.put(&1, :context, request.options[:context]),
            else: &1
        )

      result = formatter.parse_response(response.body, model, opts)

      case result do
        {:ok, parsed} ->
          {request, %{response | body: parsed}}

        {:error, reason} ->
          {request,
           ReqLLM.Error.API.Response.exception(
             reason: "Failed to parse Azure response: #{inspect(reason)}",
             status: response.status,
             response_body: response.body
           )}
      end
    end
  end

  def decode_response({request, response}) do
    reason = extract_error_message(response.body)

    {request,
     ReqLLM.Error.API.Response.exception(
       reason: reason,
       status: response.status,
       response_body: response.body
     )}
  end

  defp decode_evaluation_response(request, response) do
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

  defp extract_error_message(body) when is_map(body) do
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

  defp extract_error_message(body) when is_binary(body), do: body
  defp extract_error_message(_body), do: "Azure API error"

  def extract_usage(
        %ReqLLM.Response{provider_meta: %{operation: :evaluate}, usage: usage},
        _model
      )
      when is_map(usage),
      do: {:ok, usage}

  def extract_usage(
        %{"answers" => _answers, "usage" => usage},
        %LLMDB.Model{capabilities: %{evaluate: true}}
      )
      when is_map(usage),
      do: {:ok, usage}

  def extract_usage(body, model) do
    model_id = effective_model_id(model)
    formatter = get_formatter(model_id, model)

    if function_exported?(formatter, :extract_usage, 2) do
      call_formatter(formatter, :extract_usage, [body, model])
    else
      {:error, :no_usage_extractor}
    end
  end
end

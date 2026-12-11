defmodule ReqLLM.Providers.Azure.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [call_formatter: 3, effective_model_id: 1, get_formatter: 2]

  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse

  @spec decode_response(Request.t(), HTTPResponse.t()) :: {:ok, term()} | {:error, Exception.t()}
  def decode_response(%Request{} = request, %HTTPResponse{status: status} = response)
      when status in 200..299 do
    operation =
      Request.get_private(request, :operation) || Request.get_option(request, :operation)

    model = Request.get_private(request, :model) || Request.get_private(request, :req_llm_model)

    cond do
      operation == :evaluate or evaluation_only_model?(model) ->
        decode_evaluation_response(response)

      operation == :image ->
        ReqLLM.Images.OpenAICompatible.decode_response(request, response)

      operation == :embedding ->
        {:ok, ReqLLM.Provider.Utils.ensure_parsed_body(response.body)}

      true ->
        decode_generation_response(request, response, model)
    end
  end

  def decode_response(%Request{} = _request, %HTTPResponse{} = response) do
    reason = extract_error_message(response.body)
    {:error, ReqLLM.HTTPErrorMapping.api_response(reason, response.status, response.body)}
  end

  defp evaluation_only_model?(%LLMDB.Model{capabilities: %{evaluate: true, chat: false}}),
    do: true

  defp evaluation_only_model?(_model), do: false

  defp decode_generation_response(request, response, model) do
    model_id = effective_model_id(model)
    formatter = Request.get_private(request, :formatter) || get_formatter(model_id, model)
    opts = extract_decode_options(request)

    case formatter.parse_response(response.body, model, opts) do
      {:ok, parsed} ->
        {:ok, parsed}

      {:error, reason} ->
        {:error,
         ReqLLM.HTTPErrorMapping.api_response(
           "Failed to parse Azure response: #{inspect(reason)}",
           response.status,
           response.body
         )}
    end
  end

  defp extract_decode_options(request) do
    stored_opts =
      case Request.get_private(request, :options) do
        opts when is_list(opts) -> opts
        opts when is_map(opts) -> Enum.to_list(opts)
        _other -> []
      end

    Enum.reduce([:operation, :context, :compiled_schema, :json_repair], [], fn key, acc ->
      value =
        Request.get_private(request, key) ||
          Keyword.get(stored_opts, key) ||
          Request.get_option(request, key)

      if is_nil(value), do: acc, else: Keyword.put(acc, key, value)
    end)
  end

  defp decode_evaluation_response(response) do
    body = ReqLLM.Provider.Utils.ensure_parsed_body(response.body)

    case Codec.decode_response(body, :azure) do
      {:ok, result} ->
        {:ok, result}

      :error ->
        {:error,
         ReqLLM.HTTPErrorMapping.api_response(
           "Invalid Azure evaluation response",
           response.status,
           body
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

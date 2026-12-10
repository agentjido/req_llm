defmodule ReqLLM.Providers.AmazonBedrock.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Provider.Utils,
    only: [ensure_parsed_body: 1]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [call_formatter: 3, get_formatter_module: 1, get_model_family: 1]

  alias ReqLLM.Error

  @dialyzer :no_match

  @embedding_families %{
    "cohere" => ReqLLM.Providers.AmazonBedrock.Cohere
  }

  def extract_usage(body, model) when is_map(body) do
    # Delegate to model family formatter
    model_family = get_model_family(model.provider_model_id || model.id)
    formatter = get_formatter_module(model_family)

    if function_exported?(formatter, :extract_usage, 2) do
      call_formatter(formatter, :extract_usage, [body, model])
    else
      {:error, :no_usage_extractor}
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  def decode_response({req, %{status: 200} = resp}) do
    # Check if we're using Converse API
    formatter =
      if req.options[:use_converse] do
        ReqLLM.Providers.AmazonBedrock.Converse
      else
        req.options[:response_formatter] || get_formatter_module(req.options[:model_family])
      end

    parsed_body = ensure_parsed_body(resp.body)

    # Let the formatter handle model-specific parsing
    case formatter.parse_response(parsed_body, req.options) do
      {:ok, formatted_response} ->
        formatted_response = apply_guardrail_action(formatted_response, parsed_body)
        {req, %{resp | body: formatted_response}}

      {:error, reason} ->
        {req,
         Error.API.Response.exception(
           reason: reason,
           status: 200,
           response_body: resp.body
         )}
    end
  end

  def decode_response({req, resp}) do
    err =
      ReqLLM.Error.API.Response.exception(
        reason: error_reason(resp.status, req.options),
        status: resp.status,
        response_body: resp.body
      )

    {req, err}
  end

  defp apply_guardrail_action(response, %{"amazon-bedrock-guardrailAction" => "INTERVENED"}),
    do: %{response | finish_reason: :content_filter}

  defp apply_guardrail_action(response, _body), do: response

  # A native request body is the declared model's; Bedrock validates it against
  # the model the profile serves and says only "schema violations" when they
  # differ. Converse bodies are model-agnostic, so a 400 there is something else.
  defp error_reason(400, %{inference_profile_arn: arn, model: model_id, use_converse: false})
       when is_binary(arn) do
    "Bedrock API error (the body was built in #{model_id}'s native format and sent through #{arn}; " <>
      "a 400 here usually means the profile serves another model)"
  end

  defp error_reason(_status, _options), do: "Bedrock API error"

  @doc false

  def decode_embedding_response({req, %{status: 200} = resp}) do
    if req.private[:llm_fixture_replay] do
      {req, inject_usage_from_headers(resp)}
    else
      parsed_body = ensure_parsed_body(resp.body)
      model_family = req.options[:model_family]
      formatter = Map.get(@embedding_families, model_family)

      if function_exported?(formatter, :parse_embedding_response, 1) do
        case call_formatter(formatter, :parse_embedding_response, [parsed_body]) do
          {:ok, normalized_response} ->
            {req, inject_usage_from_headers(%{resp | body: normalized_response})}

          {:error, error} ->
            {req, error}
        end
      else
        {req, ReqLLM.Error.API.Response.exception(reason: "Unsupported embedding model family")}
      end
    end
  end

  def decode_embedding_response({req, resp}) do
    err =
      Error.API.Response.exception(
        reason: "Bedrock embedding API error",
        status: resp.status,
        response_body: resp.body
      )

    {req, err}
  end

  defp inject_usage_from_headers(%{body: body, headers: headers} = resp)
       when is_map(body) do
    case get_header_value(headers, "x-amzn-bedrock-input-token-count") do
      nil ->
        resp

      count_str ->
        case Integer.parse(count_str) do
          {count, _} ->
            usage = %{"prompt_tokens" => count, "total_tokens" => count}
            %{resp | body: Map.put(body, "usage", usage)}

          :error ->
            resp
        end
    end
  end

  defp inject_usage_from_headers(resp), do: resp

  defp get_header_value(headers, key) when is_map(headers) do
    case Map.get(headers, key) do
      [value | _] -> value
      _ -> nil
    end
  end

  defp get_header_value(headers, key) when is_list(headers) do
    case List.keyfind(headers, key, 0) do
      {_, [value | _]} -> value
      {_, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp get_header_value(_, _), do: nil
end

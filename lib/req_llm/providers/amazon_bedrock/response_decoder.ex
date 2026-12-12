defmodule ReqLLM.Providers.AmazonBedrock.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [call_formatter: 3, get_formatter_module: 1, get_model_family: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTPErrorMapping

  @dialyzer :no_match

  @embedding_families %{
    "cohere" => ReqLLM.Providers.AmazonBedrock.Cohere
  }

  def extract_usage(body, model) when is_map(body) do
    model_family = get_model_family(model.provider_model_id || model.id)
    formatter = get_formatter_module(model_family)

    if function_exported?(formatter, :extract_usage, 2) do
      call_formatter(formatter, :extract_usage, [body, model])
    else
      {:error, :no_usage_extractor}
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  @spec decode_response(Request.t(), HTTPResponse.t()) :: {:ok, term()} | {:error, Exception.t()}
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    operation = Request.get_private(req, :operation) || Request.get_option(req, :operation)

    case operation do
      :embedding -> decode_embedding_response(req, resp)
      _other -> decode_generation_response(req, resp)
    end
  end

  defp decode_generation_response(%Request{} = req, %HTTPResponse{status: status} = resp)
       when status in 200..299 do
    decode_opts = build_decode_opts(req)

    formatter =
      if decode_opts[:use_converse] do
        ReqLLM.Providers.AmazonBedrock.Converse
      else
        decode_opts[:response_formatter] || get_formatter_module(decode_opts[:model_family])
      end

    parsed_body = ensure_parsed_body(resp.body)

    case formatter.parse_response(parsed_body, decode_opts) do
      {:ok, formatted_response} ->
        {:ok, apply_guardrail_action(formatted_response, parsed_body)}

      {:error, reason} ->
        {:error, HTTPErrorMapping.api_response(reason, status, resp.body)}
    end
  end

  defp decode_generation_response(%Request{} = req, %HTTPResponse{status: status} = resp) do
    decode_opts = build_decode_opts(req)

    {:error,
     HTTPErrorMapping.api_response(
       error_reason(status, decode_opts),
       status,
       resp.body
     )}
  end

  defp apply_guardrail_action(response, %{"amazon-bedrock-guardrailAction" => "INTERVENED"}),
    do: %{response | finish_reason: :content_filter}

  defp apply_guardrail_action(response, _body), do: response

  defp error_reason(400, %{inference_profile_arn: arn, model: model_id, use_converse: false})
       when is_binary(arn) do
    "Bedrock API error (the body was built in #{model_id}'s native format and sent through #{arn}; " <>
      "a 400 here usually means the profile serves another model)"
  end

  defp error_reason(_status, _options), do: "Bedrock API error"

  @doc false
  @spec decode_embedding_response(Request.t(), HTTPResponse.t()) ::
          {:ok, term()} | {:error, Exception.t()}
  def decode_embedding_response(%Request{} = req, %HTTPResponse{status: status} = resp)
      when status in 200..299 do
    if Request.get_private(req, :llm_fixture_replay) do
      {:ok, inject_usage_from_headers(ensure_parsed_body(resp.body), resp)}
    else
      parsed_body = ensure_parsed_body(resp.body)

      model_family =
        Request.get_private(req, :model_family) || Request.get_option(req, :model_family)

      formatter = Map.get(@embedding_families, model_family)

      if function_exported?(formatter, :parse_embedding_response, 1) do
        case call_formatter(formatter, :parse_embedding_response, [parsed_body]) do
          {:ok, normalized_response} ->
            {:ok, inject_usage_from_headers(normalized_response, resp)}

          {:error, error} ->
            {:error, error}
        end
      else
        {:error, HTTPErrorMapping.api_response("Unsupported embedding model family")}
      end
    end
  end

  def decode_embedding_response(_req, %HTTPResponse{status: status} = resp) do
    {:error, HTTPErrorMapping.api_response("Bedrock embedding API error", status, resp.body)}
  end

  defp build_decode_opts(%Request{} = req) do
    stored_opts =
      case Request.get_private(req, :options) do
        opts when is_list(opts) -> Map.new(opts)
        opts when is_map(opts) -> opts
        _other -> %{}
      end

    model_id = resolve_model_id(req, stored_opts)

    base =
      stored_opts
      |> Map.merge(req.options)
      |> Map.merge(
        Map.take(req.private, [
          :context,
          :model_family,
          :use_converse,
          :operation,
          :compiled_schema,
          :tools,
          :inference_profile_arn,
          :endpoint,
          :response_formatter,
          :anthropic_structured_output_mode
        ])
      )

    if model_id, do: Map.put(base, :model, model_id), else: base
  end

  defp resolve_model_id(req, stored_opts) do
    Request.get_private(req, :model_id) ||
      case Request.get_private(req, :model) || Request.get_private(req, :req_llm_model) do
        %LLMDB.Model{} = model -> model.provider_model_id || model.id
        _other -> Request.get_option(req, :model) || Map.get(stored_opts, :model)
      end
  end

  defp inject_usage_from_headers(body, %HTTPResponse{} = resp) when is_map(body) do
    case HTTPResponse.get_header(resp, "x-amzn-bedrock-input-token-count") do
      nil ->
        body

      count_str ->
        case Integer.parse(count_str) do
          {count, _} ->
            usage = %{"prompt_tokens" => count, "total_tokens" => count}
            Map.put(body, "usage", usage)

          :error ->
            body
        end
    end
  end

  defp inject_usage_from_headers(body, _resp), do: body
end

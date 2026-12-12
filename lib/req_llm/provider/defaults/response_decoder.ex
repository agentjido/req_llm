defmodule ReqLLM.Provider.Defaults.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults.OpenAIDecoder

  @spec default_decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, term()} | {:error, Exception.t()}
  def default_decode_response(%Request{} = req, %HTTPResponse{status: status} = resp)
      when status in 200..299 do
    decode_success_response(req, resp)
  end

  def default_decode_response(%Request{} = req, %HTTPResponse{status: status} = resp) do
    decode_error_response(req, resp, status)
  end

  defp decode_success_response(req, resp) do
    operation = Request.get_private(req, :operation) || Request.get_option(req, :operation)

    case operation do
      :embedding -> {:ok, ensure_parsed_body(resp.body)}
      :speech -> {:ok, resp.body}
      :transcription -> {:ok, transcription_body(resp)}
      _other -> decode_chat_response(req, resp, operation)
    end
  end

  defp transcription_body(resp) do
    content_type = HTTPResponse.get_header(resp, "content-type") || ""

    if String.starts_with?(String.downcase(content_type), "text/"),
      do: resp.body,
      else: ensure_parsed_body(resp.body)
  end

  defp decode_error_response(req, resp, status) do
    provider_name = resolve_provider_name(req)

    {:error,
     ResponseError.exception(
       reason: "#{provider_name} API error",
       status: status,
       headers: HTTPResponse.take_headers(resp, ["retry-after"]),
       response_body: resp.body
     )}
  end

  defp resolve_provider_name(req) do
    case Request.get_private(req, :model) || Request.get_private(req, :req_llm_model) do
      %LLMDB.Model{provider: provider_id} -> get_provider_display_name(provider_id)
      _other -> "OpenAI"
    end
  end

  defp decode_chat_response(req, resp, operation) do
    model = resolve_model(req)
    body = ensure_parsed_body(resp.body)

    case OpenAIDecoder.decode_response_body_openai_format(body, model) do
      {:ok, %ReqLLM.Response{} = response} ->
        final_response =
          case operation do
            :object -> extract_and_set_object(response, req)
            _other -> response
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
        case Request.get_option(req, :model) do
          %LLMDB.Model{} = model_struct ->
            model_struct

          model_name when is_binary(model_name) ->
            %LLMDB.Model{id: model_name, provider: provider_id_from_model_name(model_name)}

          _other ->
            %LLMDB.Model{id: "unknown", provider: :unknown}
        end
    end
  end

  defp provider_id_from_model_name(model_name) do
    provider_part = model_name |> String.split(":", parts: 2) |> List.first()

    ReqLLM.Providers.list()
    |> Enum.find(:unknown, fn provider ->
      Atom.to_string(provider) == provider_part
    end)
  end

  defp extract_and_set_object(response, req) do
    opts = Request.get_private(req, :options) || []
    provider_opts = opts[:provider_options] || []
    response_format = provider_opts[:response_format]

    extracted_object =
      case response_format do
        %{type: "json_schema"} ->
          extract_from_json_schema_content(response, opts)

        %{"type" => "json_schema"} ->
          extract_from_json_schema_content(response, opts)

        _other ->
          ReqLLM.Provider.ObjectExtraction.tool_call_object(response, opts)
      end

    %{response | object: extracted_object}
  end

  defp extract_from_json_schema_content(response, opts) do
    %ReqLLM.Message{content: content_parts} = response.message

    text_content =
      Enum.find_value(content_parts, fn
        %ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text) -> text
        _other -> nil
      end)

    case text_content do
      nil ->
        nil

      json_string ->
        case ReqLLM.JSON.decode(json_string, opts) do
          {:ok, parsed_object} -> parsed_object
          {:error, _reason} -> nil
        end
    end
  end

  defp merge_response_with_context(req, response) do
    context =
      Request.get_private(req, :context) ||
        Request.get_option(req, :context) ||
        %ReqLLM.Context{messages: []}

    ReqLLM.Context.merge_response(context, response)
  end

  defp get_provider_display_name(provider_id) do
    provider_mod = ReqLLM.Provider.get!(provider_id)

    if function_exported?(provider_mod, :display_name, 0) do
      provider_mod.display_name()
    else
      provider_id |> Atom.to_string() |> String.capitalize()
    end
  rescue
    _ ->
      provider_id |> Atom.to_string() |> String.capitalize()
  end
end

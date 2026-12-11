defmodule ReqLLM.Providers.Google.ImageDecoder do
  @moduledoc false

  import ReqLLM.Providers.Google.Usage,
    only: [google_image_usage: 1, maybe_put_image_usage: 2, normalize_google_usage: 1]

  @doc false
  def decode_image_response(req, model_name, %{} = body) do
    if Map.has_key?(body, "predictions") do
      decode_imagen_response(req, model_name, body)
    else
      decode_gemini_image_response(req, model_name, body)
    end
  end

  defp decode_gemini_image_response(req, model_name, %{} = body) do
    parts = extract_candidate_parts(body)

    content_parts =
      parts
      |> Enum.map(&decode_image_part/1)
      |> Enum.reject(&is_nil/1)

    message = %ReqLLM.Message{role: :assistant, content: content_parts}

    usage =
      case Map.get(body, "usageMetadata") do
        usage_metadata when is_map(usage_metadata) -> normalize_google_usage(usage_metadata)
        _ -> %{}
      end

    image_usage = google_image_usage(body)
    usage = maybe_put_image_usage(usage, image_usage)
    usage = if usage != %{}, do: usage

    base_response = %ReqLLM.Response{
      id: image_response_id(),
      model: model_name,
      context: request_context(req),
      message: message,
      object: nil,
      stream?: false,
      stream: nil,
      usage: usage,
      finish_reason: :stop,
      provider_meta: %{"google" => Map.delete(body, "candidates")},
      error: nil
    }

    ReqLLM.Context.merge_response(base_response.context, base_response)
  end

  defp decode_imagen_response(req, model_name, %{} = body) do
    content_parts =
      body
      |> Map.get("predictions", [])
      |> Enum.map(&decode_imagen_prediction/1)
      |> Enum.reject(&is_nil/1)

    base_response = %ReqLLM.Response{
      id: image_response_id(),
      model: model_name,
      context: request_context(req),
      message: %ReqLLM.Message{role: :assistant, content: content_parts},
      object: nil,
      stream?: false,
      stream: nil,
      usage: nil,
      finish_reason: :stop,
      provider_meta: %{"google" => Map.delete(body, "predictions")},
      error: nil
    }

    ReqLLM.Context.merge_response(base_response.context, base_response)
  end

  defp extract_candidate_parts(%{"candidates" => candidates}) when is_list(candidates) do
    Enum.flat_map(candidates, fn
      %{"content" => %{"parts" => parts}} when is_list(parts) -> parts
      _ -> []
    end)
  end

  defp extract_candidate_parts(_), do: []

  defp decode_image_part(%{"text" => text}) when is_binary(text) and text != "" do
    %ReqLLM.Message.ContentPart{type: :text, text: text}
  end

  defp decode_image_part(%{"inlineData" => inline}) when is_map(inline) do
    decode_inline_data(inline)
  end

  defp decode_image_part(%{"inline_data" => inline}) when is_map(inline) do
    decode_inline_data(inline)
  end

  defp decode_image_part(_), do: nil

  defp decode_imagen_prediction(%{"bytesBase64Encoded" => b64, "mimeType" => mime_type})
       when is_binary(b64) and is_binary(mime_type) do
    %ReqLLM.Message.ContentPart{type: :image, data: Base.decode64!(b64), media_type: mime_type}
  end

  defp decode_imagen_prediction(%{"gcsUri" => uri, "mimeType" => mime_type})
       when is_binary(uri) and is_binary(mime_type) do
    ReqLLM.Message.ContentPart.image_url(uri, %{media_type: mime_type})
  end

  defp decode_imagen_prediction(_), do: nil

  defp decode_inline_data(%{"data" => b64, "mimeType" => mime_type})
       when is_binary(b64) and is_binary(mime_type) do
    %ReqLLM.Message.ContentPart{type: :image, data: Base.decode64!(b64), media_type: mime_type}
  end

  defp decode_inline_data(%{"data" => b64, "mime_type" => mime_type})
       when is_binary(b64) and is_binary(mime_type) do
    %ReqLLM.Message.ContentPart{type: :image, data: Base.decode64!(b64), media_type: mime_type}
  end

  defp decode_inline_data(_), do: nil

  defp request_context(%ReqLLM.HTTP.Request{} = req) do
    ReqLLM.HTTP.Request.get_private(req, :context) ||
      ReqLLM.HTTP.Request.get_option(req, :context) ||
      %ReqLLM.Context{messages: []}
  end

  defp request_context(%{options: options}) when is_map(options) or is_list(options) do
    options[:context] || %ReqLLM.Context{messages: []}
  end

  defp request_context(_req), do: %ReqLLM.Context{messages: []}

  defp image_response_id do
    "img_" <> (:crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false))
  end
end

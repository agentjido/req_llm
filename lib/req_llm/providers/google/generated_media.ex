defmodule ReqLLM.Providers.Google.GeneratedMedia do
  @moduledoc false

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response.MediaCapture

  @spec buffered(ReqLLM.Response.t(), [map()], keyword() | map()) :: ReqLLM.Response.t()
  def buffered(response, parts, opts) do
    case MediaCapture.new(opts) do
      nil ->
        response

      capture ->
        updated = Enum.reduce(parts, capture, &add/2)
        %{response | provider_meta: MediaCapture.put(response.provider_meta, updated)}
    end
  end

  @spec stream([map()], [ReqLLM.StreamChunk.t()], term(), MediaCapture.t()) ::
          {[ReqLLM.StreamChunk.t()], {:generated_media, term(), MediaCapture.t()}}
  def stream(parts, chunks, state, capture) do
    updated = Enum.reduce(parts, capture, &add/2)
    {MediaCapture.emit(chunks, capture, updated), {:generated_media, state, updated}}
  end

  defp add(%{"thought" => true}, capture), do: capture

  defp add(part, capture) when is_map(part) do
    with %{"data" => encoded} = inline when is_binary(encoded) <-
           part["inlineData"] || part["inline_data"],
         mime when is_binary(mime) and mime != "" <- inline["mimeType"] || inline["mime_type"],
         {:ok, data} when data != "" <-
           Base.decode64(encoded, padding: false, ignore: :whitespace) do
      media = content_part(data, mime, inline)

      MediaCapture.add(capture, media, %{
        "source" => "assistant",
        "protocol" => "google_generate_content"
      })
    else
      _ -> capture
    end
  end

  defp add(_, capture), do: capture

  defp content_part(data, "image/" <> _ = mime, _inline), do: ContentPart.image(data, mime)

  defp content_part(data, mime, inline) do
    %ContentPart{
      type: :file,
      data: data,
      media_type: mime,
      filename: inline["displayName"] || inline["display_name"]
    }
  end
end

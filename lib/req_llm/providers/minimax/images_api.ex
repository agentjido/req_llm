defmodule ReqLLM.Providers.Minimax.ImagesAPI do
  @moduledoc """
  MiniMax Images API driver.

  Implements request/response handling for MiniMax image generation via the
  native `POST /v1/image_generation` endpoint. MiniMax is not OpenAI-compatible
  for images: the response is a flat `data.image_urls[]` / `data.image_base64[]`
  shape and the request uses `response_format: "url" | "base64"`.
  """

  import ReqLLM.Provider.Media,
    only: [
      maybe_put_boolean: 3,
      maybe_put_integer: 3,
      maybe_put_string: 3,
      model_id: 1,
      to_options_map: 1
    ]

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Minimax.Shared
  alias ReqLLM.Response

  @known_size_to_aspect_ratio %{
    "1024x1024" => "1:1",
    "1280x720" => "16:9",
    "720x1280" => "9:16",
    "1248x832" => "3:2",
    "832x1248" => "2:3",
    "1152x864" => "4:3",
    "864x1152" => "3:4",
    "1344x576" => "21:9"
  }

  @spec path() :: String.t()
  def path, do: "/image_generation"

  @spec build_body(atom(), LLMDB.Model.t() | String.t(), String.t() | nil, keyword() | map()) ::
          map()
  def build_body(:image, model, prompt, opts) do
    opts_map = to_options_map(opts)
    {aspect_ratio, width, height} = resolve_dimensions(opts_map[:aspect_ratio], opts_map[:size])

    %{
      "model" => model_id(model) || opts_map[:model],
      "prompt" => prompt || opts_map[:prompt]
    }
    |> maybe_put_integer("n", opts_map[:n])
    |> maybe_put_string("aspect_ratio", aspect_ratio)
    |> maybe_put_integer("width", width)
    |> maybe_put_integer("height", height)
    |> maybe_put_integer("seed", opts_map[:seed])
    |> maybe_put_string(
      "response_format",
      ReqLLM.Provider.Media.image_format(opts_map[:response_format], "base64")
    )
    |> maybe_put_boolean(
      "prompt_optimizer",
      Shared.option(opts_map, :prompt_optimizer)
    )
    |> maybe_put_subject_reference(Shared.option(opts_map, :subject_reference))
  end

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, Response.t()} | {:error, Exception.t()}
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    body = ensure_parsed_body(resp.body)

    with :ok <- Shared.status_error(body, "MiniMax image generation failed"),
         :ok <- Shared.check_http_status(resp, "MiniMax Images API error") do
      {:ok, decode_images_response(req, body)}
    end
  end

  defp decode_images_response(req, %{} = body) do
    data = Map.get(body, "data") || %{}

    urls =
      for url <- Map.get(data, "image_urls") || [],
          is_binary(url),
          do: %ContentPart{type: :image_url, url: url}

    images =
      for b64 <- Map.get(data, "image_base64") || [], is_binary(b64), do: decode_b64_item(b64)

    parts = urls ++ images

    ReqLLM.Images.ResponseBuilder.generated(req, body, "minimax", parts, Map.get(body, "id"))
  end

  defp decode_b64_item(b64) do
    data = Base.decode64!(b64)

    ContentPart.image(data, image_media_type(data))
  end

  defp resolve_dimensions(nil, size) when is_binary(size) do
    case Map.fetch(@known_size_to_aspect_ratio, size) do
      {:ok, aspect_ratio} -> {aspect_ratio, nil, nil}
      :error -> parse_dimensions(size)
    end
  end

  defp resolve_dimensions(nil, {width, height})
       when is_integer(width) and is_integer(height) do
    resolve_dimensions(nil, "#{width}x#{height}")
  end

  defp resolve_dimensions(aspect_ratio, _size), do: {aspect_ratio, nil, nil}

  defp parse_dimensions(size) do
    with [width, height] <- String.split(size, "x", parts: 2),
         {width, ""} <- Integer.parse(width),
         {height, ""} <- Integer.parse(height) do
      {nil, width, height}
    else
      _ -> {nil, nil, nil}
    end
  end

  defp image_media_type(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"

  defp image_media_type(<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>),
    do: "image/png"

  defp image_media_type(<<"RIFF", _size::binary-size(4), "WEBP", _::binary>>), do: "image/webp"
  defp image_media_type(<<"GIF87a", _::binary>>), do: "image/gif"
  defp image_media_type(<<"GIF89a", _::binary>>), do: "image/gif"
  defp image_media_type(_data), do: "application/octet-stream"

  defp maybe_put_subject_reference(body, nil), do: body

  defp maybe_put_subject_reference(body, reference) when is_map(reference) do
    Map.put(body, "subject_reference", [reference_to_wire(reference)])
  end

  defp maybe_put_subject_reference(body, references) when is_list(references) do
    wire_refs =
      if Keyword.keyword?(references) do
        [reference_to_wire(references)]
      else
        Enum.map(references, &reference_to_wire/1)
      end

    Map.put(body, "subject_reference", wire_refs)
  end

  defp maybe_put_subject_reference(body, _), do: body

  defp reference_to_wire(ref) when is_list(ref) do
    %{
      "type" => to_string(Keyword.get(ref, :type, "character")),
      "image_file" => Keyword.get(ref, :image_file)
    }
  end

  defp reference_to_wire(ref) when is_map(ref) do
    %{
      "type" => Map.get(ref, "type", Map.get(ref, :type, "character")),
      "image_file" => Map.get(ref, "image_file", Map.get(ref, :image_file))
    }
  end
end

defmodule ReqLLM.Providers.XAI.ImagesAPI do
  @moduledoc """
  xAI Images API driver.

  Implements request/response handling for xAI image generation.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response

  @spec path() :: String.t()
  def path, do: "/images/generations"

  @spec build_body(atom(), LLMDB.Model.t() | String.t(), String.t() | nil, keyword() | map()) ::
          map()
  def build_body(:image, model, prompt, opts) do
    opts_map = to_options_map(opts)

    %{
      "model" => model_id(model) || opts_map[:model],
      "prompt" => prompt || opts_map[:prompt],
      "n" => opts_map[:n] || 1,
      "response_format" => xai_response_format(opts_map[:response_format])
    }
    |> maybe_put_string("aspect_ratio", opts_map[:aspect_ratio])
  end

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, Response.t()} | {:error, Exception.t()}
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    case resp.status do
      200 ->
        body = ensure_parsed_body(resp.body)
        {:ok, decode_images_response(req, body)}

      status ->
        {:error,
         ReqLLM.Error.API.Response.exception(
           reason: "xAI Images API error",
           status: status,
           headers: HTTPResponse.take_headers(resp, ["retry-after"]),
           response_body: resp.body
         )}
    end
  end

  defp decode_images_response(req, %{} = body) do
    data = Map.get(body, "data", [])

    parts =
      data
      |> Enum.map(&decode_image_item/1)
      |> Enum.reject(&is_nil/1)

    message = %Message{role: :assistant, content: parts}
    image_usage = ReqLLM.Usage.Image.build_generated(length(parts))

    usage =
      if map_size(image_usage) > 0 do
        %{image_usage: image_usage}
      end

    base_response = %Response{
      id: image_response_id(),
      model: request_model_id(req),
      context:
        Request.get_private(req, :context) || Request.get_option(req, :context) ||
          %Context{messages: []},
      message: message,
      object: nil,
      stream?: false,
      stream: nil,
      usage: usage,
      finish_reason: :stop,
      provider_meta: %{"xai" => Map.delete(body, "data")},
      error: nil
    }

    Context.merge_response(base_response.context, base_response)
  end

  defp decode_image_item(%{"b64_json" => b64} = item) when is_binary(b64) do
    revised_prompt = Map.get(item, "revised_prompt")
    metadata = if is_binary(revised_prompt), do: %{revised_prompt: revised_prompt}, else: %{}

    %ContentPart{
      type: :image,
      data: Base.decode64!(b64),
      media_type: "image/png",
      metadata: metadata
    }
  end

  defp decode_image_item(%{"url" => url} = item) when is_binary(url) do
    revised_prompt = Map.get(item, "revised_prompt")
    metadata = if is_binary(revised_prompt), do: %{revised_prompt: revised_prompt}, else: %{}
    %ContentPart{type: :image_url, url: url, metadata: metadata}
  end

  defp decode_image_item(_), do: nil

  defp xai_response_format(:url), do: "url"
  defp xai_response_format(:binary), do: "b64_json"
  defp xai_response_format(other) when is_binary(other), do: other
  defp xai_response_format(_), do: "b64_json"

  defp maybe_put_string(body, _key, nil), do: body

  defp maybe_put_string(body, key, value) when is_atom(value) do
    Map.put(body, key, Atom.to_string(value))
  end

  defp maybe_put_string(body, key, value) when is_binary(value) do
    Map.put(body, key, value)
  end

  defp maybe_put_string(body, _key, _), do: body

  defp request_model_id(req) do
    model_id(Request.get_private(req, :model) || Request.get_private(req, :req_llm_model)) ||
      Request.get_option(req, :model) ||
      "unknown"
  end

  defp model_id(%LLMDB.Model{} = model), do: model.provider_model_id || model.id
  defp model_id(id) when is_binary(id), do: id
  defp model_id(_other), do: nil

  defp to_options_map(opts) when is_map(opts), do: opts
  defp to_options_map(opts) when is_list(opts), do: Map.new(opts)
  defp to_options_map(_other), do: %{}

  defp image_response_id do
    "img_" <> (:crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false))
  end
end

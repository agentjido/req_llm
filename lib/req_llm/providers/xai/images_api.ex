defmodule ReqLLM.Providers.XAI.ImagesAPI do
  @moduledoc """
  xAI Images API driver.

  Implements request/response handling for xAI image generation.
  """

  import ReqLLM.Provider.Media, only: [maybe_put_string: 3, model_id: 1, to_options_map: 1]
  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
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
      "response_format" =>
        ReqLLM.Provider.Media.image_format(opts_map[:response_format], "b64_json")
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

    parts = ReqLLM.Images.OpenAICompatible.decode_image_parts(data, "image/png")
    ReqLLM.Images.ResponseBuilder.generated(req, body, "xai", parts)
  end
end

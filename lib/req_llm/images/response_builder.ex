defmodule ReqLLM.Images.ResponseBuilder do
  @moduledoc false

  alias ReqLLM.{Context, Message, Response}
  alias ReqLLM.HTTP.Request

  def generated(req, body, provider, parts, id \\ nil) do
    image_usage = ReqLLM.Usage.Image.build_generated(length(parts))
    usage = if map_size(image_usage) > 0, do: %{image_usage: image_usage}

    context =
      Request.get_private(req, :context) || Request.get_option(req, :context) ||
        %Context{messages: []}

    build(
      context,
      ReqLLM.Provider.Media.request_model_id(req) || "unknown",
      parts,
      usage,
      %{provider => Map.delete(body, "data")},
      id
    )
  end

  def build(context, model, parts, usage, provider_meta, id \\ nil) do
    response = %Response{
      id: id || image_response_id(),
      model: model,
      context: context,
      message: %Message{role: :assistant, content: parts},
      object: nil,
      stream?: false,
      stream: nil,
      usage: usage,
      finish_reason: :stop,
      provider_meta: provider_meta,
      error: nil
    }

    Context.merge_response(context, response)
  end

  defp image_response_id do
    "img_" <> (:crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false))
  end
end

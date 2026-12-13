defmodule ReqLLM.Provider.Media do
  @moduledoc false

  alias ReqLLM.HTTP.Request

  @attachment_types %{
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".png" => "image/png",
    ".gif" => "image/gif",
    ".webp" => "image/webp",
    ".pdf" => "application/pdf"
  }

  def attachment_type(path, extra_types, default) do
    extension = path |> Path.extname() |> String.downcase()
    Map.get(@attachment_types, extension) || Map.get(extra_types, extension, default)
  end

  def image_format(:url, _default), do: "url"
  def image_format(format, _default) when is_binary(format), do: format
  def image_format(_, default), do: default

  @spec maybe_put_string(map(), String.t(), term()) :: map()
  def maybe_put_string(body, _key, nil), do: body

  def maybe_put_string(body, key, value) when is_atom(value) do
    Map.put(body, key, Atom.to_string(value))
  end

  def maybe_put_string(body, key, value) when is_binary(value), do: Map.put(body, key, value)
  def maybe_put_string(body, _key, _value), do: body

  @spec maybe_put_integer(map(), String.t(), term()) :: map()
  def maybe_put_integer(body, key, value) when is_integer(value), do: Map.put(body, key, value)
  def maybe_put_integer(body, _key, _value), do: body

  @spec maybe_put_boolean(map(), String.t(), term()) :: map()
  def maybe_put_boolean(body, key, value) when is_boolean(value), do: Map.put(body, key, value)
  def maybe_put_boolean(body, _key, _value), do: body

  @spec request_model_id(Request.t()) :: String.t() | nil
  def request_model_id(req) do
    model_id(Request.get_private(req, :model) || Request.get_private(req, :req_llm_model)) ||
      Request.get_option(req, :model)
  end

  @spec model_id(term()) :: String.t() | nil
  def model_id(%LLMDB.Model{} = model), do: model.provider_model_id || model.id
  def model_id(id) when is_binary(id), do: id
  def model_id(_other), do: nil

  @spec to_options_map(term()) :: map()
  def to_options_map(opts) when is_map(opts), do: opts
  def to_options_map(opts) when is_list(opts), do: Map.new(opts)
  def to_options_map(_other), do: %{}
end

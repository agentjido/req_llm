defmodule ReqLLM.Transcription.OpenAICompatible do
  @moduledoc false

  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.HTTPRequest

  def build_request(provider, model, audio_data, opts, endpoint, headers) do
    media_type = Keyword.get(opts, :media_type, "audio/mpeg")
    timeout = Keyword.get(opts, :receive_timeout, 120_000)
    filename = "audio.#{Defaults.media_type_to_extension(media_type)}"

    fields =
      [
        file: {audio_data, filename: filename, content_type: media_type},
        model: endpoint.provider_model_id,
        response_format: Map.get(endpoint, :response_format, "json")
      ]
      |> put_field({:language, opts[:language]})
      |> put_provider_fields(opts[:provider_options])

    private =
      HTTPRequest.base_private(provider, model, :transcription, opts, %{
        audio_bytes: byte_size(audio_data),
        media_type: media_type
      })

    HTTPRequest.build(
      method: :post,
      base_url: endpoint.base_url,
      url: endpoint.path,
      headers: headers,
      opts: opts,
      default_timeout: timeout,
      default_pool_timeout: true,
      request_options: %{
        form_multipart: fields,
        operation: :transcription,
        model: endpoint.provider_model_id
      },
      private: private
    )
  end

  defp put_provider_fields(fields, opts) when is_list(opts) or is_map(opts) do
    Enum.reduce(opts, fields, fn field, acc -> put_field(acc, field) end)
  end

  defp put_provider_fields(fields, _opts), do: fields

  defp put_field(fields, {_key, nil}), do: fields
  defp put_field(fields, {key, _value}) when key in [:file, :model, "file", "model"], do: fields

  defp put_field(fields, {key, values})
       when key in [:timestamp_granularities, "timestamp_granularities"] and is_list(values) do
    fields ++ Enum.map(values, &{:"timestamp_granularities[]", to_string(&1)})
  end

  defp put_field(fields, {key, value}) do
    name = to_string(key)

    case Enum.find(fields, fn {existing_key, _} -> to_string(existing_key) == name end) do
      {existing_key, _} ->
        List.keyreplace(fields, existing_key, 0, {existing_key, to_string(value)})

      nil ->
        fields ++ [{key, to_string(value)}]
    end
  end
end

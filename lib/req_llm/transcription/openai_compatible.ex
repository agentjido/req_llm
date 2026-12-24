defmodule ReqLLM.Transcription.OpenAICompatible do
  @moduledoc false

  alias ReqLLM.Provider.Defaults

  @spec build_request(LLMDB.Model.t(), binary(), keyword(), map(), String.t() | :none) ::
          Req.Request.t()
  def build_request(model, audio_data, opts, endpoint, credential) do
    http_opts = Keyword.get(opts, :req_http_options, [])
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

    Req.new(
      [
        url: endpoint.path,
        method: :post,
        base_url: endpoint.base_url,
        receive_timeout: timeout,
        form_multipart: fields
      ] ++
        auth_options(credential) ++ Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
    )
    |> put_authorization(credential)
    |> ReqLLM.Step.Retry.attach(opts)
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Telemetry.attach(
      model,
      opts
      |> Keyword.put(:operation, :transcription)
      |> Keyword.put(:audio_bytes, byte_size(audio_data))
      |> Keyword.put(:media_type, media_type)
    )
    |> ReqLLM.Step.Fixture.maybe_attach(model, opts)
  end

  defp auth_options(:none), do: []
  defp auth_options(token), do: [auth: {:bearer, token}]

  defp put_authorization(request, :none), do: ReqLLM.Auth.validate_request!(request, :none)

  defp put_authorization(request, token),
    do: Req.Request.put_header(request, "authorization", "Bearer #{token}")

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

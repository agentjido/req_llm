defmodule ReqLLM.Provider.Defaults.RequestPreparation do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.Provider.Defaults.Attach

  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_request(provider_mod, operation, model_spec, input, opts) do
    case operation do
      :chat ->
        prepare_chat_request(provider_mod, model_spec, input, opts)

      :object ->
        prepare_object_request(provider_mod, model_spec, input, opts)

      :embedding ->
        prepare_embedding_request(provider_mod, model_spec, input, opts)

      :transcription ->
        prepare_transcription_request(provider_mod, model_spec, input, opts)

      :speech ->
        prepare_speech_request(provider_mod, model_spec, input, opts)

      _ ->
        supported_operations = [:chat, :object, :embedding, :transcription, :speech]

        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "operation: #{inspect(operation)} not supported by #{inspect(provider_mod)}. Supported operations: #{inspect(supported_operations)}"
         )}
    end
  end

  @spec prepare_chat_request(module(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_chat_request(provider_mod, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         opts_with_context = Keyword.put(opts, :context, context),
         http_opts = Keyword.get(opts, :req_http_options, []),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(provider_mod, :chat, model, opts_with_context) do
      req_keys =
        provider_mod.supported_provider_options() ++
          [:context, :operation, :text, :stream, :model, :provider_options]

      request =
        Req.new(
          [
            url: "/chat/completions",
            method: :post,
            receive_timeout: Keyword.get(processed_opts, :receive_timeout, 30_000)
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: Keyword.get(processed_opts, :base_url, provider_mod.default_base_url())
            ]
        )
        |> provider_mod.attach(model, processed_opts)

      {:ok, request}
    end
  end

  @spec prepare_object_request(module(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_object_request(provider_mod, model_spec, prompt, opts) do
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)

    structured_output_tool =
      ReqLLM.Tool.new!(
        name: "structured_output",
        description: "Generate structured output matching the provided schema",
        parameter_schema: compiled_schema.schema,
        callback: fn _args -> {:ok, "structured output generated"} end
      )

    # Check if model supports forced tool choice (specific tool by name)
    # If not, fall back to "required" which just requires *some* tool call
    tool_choice = get_tool_choice_for_model(model_spec)

    opts_with_tool =
      opts
      |> Keyword.update(:tools, [structured_output_tool], &[structured_output_tool | &1])
      |> Keyword.put(:tool_choice, tool_choice)
      |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec,
        fallback: 4096,
        provider_module: provider_mod,
        operation: :object
      )
      |> Keyword.put(:operation, :object)

    prepare_chat_request(provider_mod, model_spec, prompt, opts_with_tool)
  end

  @spec prepare_json_schema_object_request(module(), term(), term(), keyword(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_json_schema_object_request(provider_mod, model_spec, prompt, opts, options \\ []) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, opts} <-
           ReqLLM.Provider.Options.normalize_namespaced_provider_options(
             provider_mod,
             :object,
             model,
             opts
           ) do
      compiled_schema = Keyword.fetch!(opts, :compiled_schema)
      response_format = json_schema_response_format(compiled_schema, options)

      object_opts =
        opts
        |> put_provider_option(:response_format, response_format)
        |> ReqLLM.Provider.Options.put_model_max_tokens_default(model,
          fallback: 4096,
          provider_module: provider_mod,
          operation: :object
        )
        |> Keyword.put(:operation, :object)

      prepare_chat_request(provider_mod, model, prompt, object_opts)
    end
  end

  defp json_schema_response_format(compiled_schema, options) do
    json_schema = %{
      name: Map.get(compiled_schema, :name, "structured_output"),
      schema: ReqLLM.Schema.to_json(compiled_schema.schema)
    }

    %{
      type: "json_schema",
      json_schema: maybe_put_strict(json_schema, Keyword.get(options, :strict))
    }
  end

  defp maybe_put_strict(json_schema, nil), do: json_schema
  defp maybe_put_strict(json_schema, strict), do: Map.put(json_schema, :strict, strict)

  defp put_provider_option(opts, key, value) do
    Keyword.update(opts, :provider_options, [{key, value}], fn provider_options ->
      provider_options |> Enum.to_list() |> Keyword.put(key, value)
    end)
  end

  defp get_tool_choice_for_model(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} ->
        forced_choice = get_in(model.capabilities, [:tools, :forced_choice])

        if forced_choice == false do
          "required"
        else
          %{type: "function", function: %{name: "structured_output"}}
        end

      _ ->
        # Default to forced choice if we can't look up the model
        %{type: "function", function: %{name: "structured_output"}}
    end
  end

  @spec prepare_embedding_request(module(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_embedding_request(provider_mod, model_spec, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         opts_with_text = Keyword.merge(opts, text: text, operation: :embedding),
         http_opts = Keyword.get(opts, :req_http_options, []),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(provider_mod, :embedding, model, opts_with_text) do
      req_keys =
        provider_mod.supported_provider_options() ++
          [:context, :operation, :text, :stream, :model, :provider_options]

      request =
        Req.new(
          [
            url: "/embeddings",
            method: :post,
            receive_timeout: Keyword.get(processed_opts, :receive_timeout, 30_000)
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: Keyword.get(processed_opts, :base_url, provider_mod.default_base_url())
            ]
        )
        |> provider_mod.attach(model, processed_opts)

      {:ok, request}
    end
  end

  @spec prepare_transcription_request(module(), term(), binary(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_transcription_request(provider_mod, model_spec, audio_data, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      http_opts = Keyword.get(opts, :req_http_options, [])
      media_type = Keyword.get(opts, :media_type, "audio/mpeg")
      language = Keyword.get(opts, :language)
      provider_options = Keyword.get(opts, :provider_options, [])
      timeout = Keyword.get(opts, :receive_timeout, 120_000)

      ext = media_type_to_extension(media_type)
      filename = "audio.#{ext}"

      # Build multipart form fields using Req's form_multipart format:
      # field_name: value or field_name: {value, filename: ..., content_type: ...}
      form_parts =
        [
          file: {audio_data, filename: filename, content_type: media_type},
          model: model.id,
          response_format: "verbose_json"
        ]
        |> maybe_add_part(:language, language)
        |> maybe_add_provider_parts(provider_options)

      api_key = ReqLLM.Keys.get!(model, opts)

      request =
        Req.new(
          [
            url: "/audio/transcriptions",
            method: :post,
            base_url: Keyword.get(opts, :base_url, provider_mod.default_base_url()),
            receive_timeout: timeout,
            form_multipart: form_parts,
            auth: {:bearer, api_key}
          ] ++ Attach.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.put_header("authorization", "Bearer #{api_key}")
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

      {:ok, request}
    end
  end

  @spec media_type_to_extension(String.t()) :: String.t()
  def media_type_to_extension("audio/mpeg"), do: "mp3"
  def media_type_to_extension("audio/mp4"), do: "mp4"
  def media_type_to_extension("audio/wav"), do: "wav"
  def media_type_to_extension("audio/webm"), do: "webm"
  def media_type_to_extension("audio/ogg"), do: "ogg"
  def media_type_to_extension("audio/flac"), do: "flac"
  def media_type_to_extension("audio/opus"), do: "opus"
  def media_type_to_extension(_), do: "mp3"

  defp maybe_add_part(parts, _key, nil), do: parts
  defp maybe_add_part(parts, key, value), do: parts ++ [{key, to_string(value)}]

  defp maybe_add_provider_parts(parts, opts) when is_list(opts) do
    Enum.reduce(opts, parts, fn {key, value}, acc ->
      case value do
        nil -> acc
        val -> acc ++ [{key, to_string(val)}]
      end
    end)
  end

  defp maybe_add_provider_parts(parts, opts) when is_map(opts) do
    maybe_add_provider_parts(parts, Map.to_list(opts))
  end

  defp maybe_add_provider_parts(parts, _), do: parts

  @spec prepare_speech_request(module(), term(), String.t(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, Exception.t()}
  def prepare_speech_request(provider_mod, model_spec, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      http_opts = Keyword.get(opts, :req_http_options, [])
      voice = Keyword.get(opts, :voice, "alloy")
      speed = Keyword.get(opts, :speed)
      output_format = Keyword.get(opts, :output_format, :mp3)
      provider_options = Keyword.get(opts, :provider_options, [])
      timeout = Keyword.get(opts, :receive_timeout, 120_000)

      body =
        %{
          model: model.id,
          input: text,
          voice: voice,
          response_format: to_string(output_format)
        }
        |> maybe_put(:speed, speed)
        |> maybe_put_speech_provider_options(provider_options)

      credential = ReqLLM.Auth.resolve!(model, opts)

      request =
        Req.new(
          [
            url: "/audio/speech",
            method: :post,
            base_url: Keyword.get(opts, :base_url, provider_mod.default_base_url()),
            receive_timeout: timeout,
            body: Jason.encode!(body),
            # Disable Req's automatic JSON decoding — response is raw audio binary
            decode_body: false
          ] ++
            speech_auth_options(credential) ++
            Attach.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> ReqLLM.Auth.validate_request!(credential)
        |> Req.Request.put_header("content-type", "application/json")
        |> put_speech_authorization_header(credential)
        |> ReqLLM.Step.Retry.attach(opts)
        |> ReqLLM.Step.Error.attach()
        |> ReqLLM.Step.Telemetry.attach(
          model,
          opts
          |> Keyword.put(:operation, :speech)
          |> Keyword.put(:text, text)
          |> Keyword.put(:voice, voice)
          |> Keyword.put(:output_format, output_format)
        )
        |> ReqLLM.Step.Fixture.maybe_attach(model, opts)

      {:ok, request}
    end
  end

  defp speech_auth_options(:none), do: []
  defp speech_auth_options(credential), do: [auth: {:bearer, credential.token}]

  defp put_speech_authorization_header(request, :none), do: request

  defp put_speech_authorization_header(request, credential) do
    Req.Request.put_header(request, "authorization", "Bearer #{credential.token}")
  end

  defp maybe_put_speech_provider_options(body, opts) when is_list(opts) do
    Enum.reduce(opts, body, fn
      {_key, nil}, acc -> acc
      {:instructions, value}, acc -> Map.put(acc, :instructions, value)
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end

  defp maybe_put_speech_provider_options(body, opts) when is_map(opts) do
    maybe_put_speech_provider_options(body, Map.to_list(opts))
  end

  defp maybe_put_speech_provider_options(body, _), do: body
end

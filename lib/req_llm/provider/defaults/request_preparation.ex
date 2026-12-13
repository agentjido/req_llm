defmodule ReqLLM.Provider.Defaults.RequestPreparation do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.HTTPRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.StructuredOutput

  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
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

      _other ->
        supported = [:chat, :object, :embedding, :transcription, :speech]

        unsupported_operation(provider_mod, operation, supported)
    end
  end

  def unsupported_operation(provider, operation, supported) do
    {:error,
     Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(provider)}. Supported operations: #{inspect(supported)}"
     )}
  end

  @doc false
  def normalize_context(%ReqLLM.Context{} = context, opts) do
    if context_needs_normalization?(context, opts) do
      ReqLLM.Context.normalize(context, opts)
    else
      {:ok, context}
    end
  end

  def normalize_context(prompt, opts), do: ReqLLM.Context.normalize(prompt, opts)

  defp context_needs_normalization?(%ReqLLM.Context{} = context, opts) do
    needs_system? =
      is_binary(Keyword.get(opts, :system_prompt)) and
        not Enum.any?(context.messages, &(&1.role == :system))

    opts_tools = Keyword.get(opts, :tools)
    needs_tools? = is_list(opts_tools) and opts_tools != [] and context.tools != opts_tools

    needs_system? or needs_tools?
  end

  @doc false
  def prepare_rerank_request(
        provider,
        model_spec,
        %{query: query, documents: documents},
        opts,
        build
      ) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- HTTPRequest.validate_provider(provider, model),
         opts_with_input =
           opts
           |> Keyword.put(:query, query)
           |> Keyword.put(:documents, documents)
           |> Keyword.put(:operation, :rerank),
         {:ok, processed_opts} <-
           Options.process(provider, :rerank, model, opts_with_input) do
      api_key = ReqLLM.Keys.get!(model, processed_opts)
      {path, body} = build.(model, processed_opts)

      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> api_key}
      ]

      private =
        HTTPRequest.base_private(provider, model, :rerank, processed_opts, %{
          query: query,
          documents: documents
        })

      {:ok,
       HTTPRequest.build(
         base_url: Keyword.get(processed_opts, :base_url, provider.default_base_url()),
         url: path,
         headers: headers,
         opts: processed_opts,
         request_options: %{json: body},
         private: private
       )}
    end
  end

  def prepare_planned_request(%{operation: :object} = plan, prompt) do
    opts = object_options(plan.provider_module, plan.model, plan.options)
    prepare_planned_chat(Options.object_plan(plan, opts), prompt)
  end

  def prepare_planned_request(plan, prompt), do: prepare_planned_chat(plan, prompt)

  def prepare_planned_chat(plan, prompt) do
    prepare_chat_request(plan.provider_module, plan.model, prompt, plan.options, [], plan)
  end

  @spec prepare_chat_request(module(), term(), term(), keyword(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_chat_request(provider_mod, model_spec, prompt, opts, config \\ []) do
    prepare_chat_request(provider_mod, model_spec, prompt, opts, config, nil)
  end

  defp prepare_chat_request(provider_mod, model_spec, prompt, opts, config, plan) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- maybe_validate_provider(provider_mod, model, config),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts} <-
           Options.process(provider_mod, :chat, model, opts_with_context, plan),
         default_op = Keyword.get(config, :default_operation, :chat),
         operation =
           Keyword.get(processed_opts, :operation, Keyword.get(opts, :operation, default_op)),
         {:ok, body} <-
           invoke_build_body(provider_mod, operation, model, context, processed_opts),
         {:ok, auth_headers} <-
           resolve_auth_headers(provider_mod, model, processed_opts, config) do
      ordered_body = ReqLLM.Schema.apply_property_ordering(body)
      stream? = Keyword.get(processed_opts, :stream, false) == true

      headers =
        [{"content-type", "application/json"}] ++
          auth_headers ++ Keyword.get(config, :headers, [])

      base_url =
        Keyword.get(
          config,
          :base_url,
          Keyword.get(processed_opts, :base_url, provider_mod.default_base_url())
        )

      default_timeout =
        Keyword.get_lazy(config, :default_timeout, fn ->
          HTTPRequest.default_chat_receive_timeout(ordered_body, stream?)
        end)

      extra_private =
        Map.merge(%{context: context, stream: stream?}, Keyword.get(config, :extra_private, %{}))

      private =
        HTTPRequest.base_private(provider_mod, model, operation, processed_opts, extra_private)

      {:ok,
       HTTPRequest.build(
         method: :post,
         base_url: base_url,
         url: Keyword.get(config, :path, "/chat/completions"),
         headers: headers,
         stream: stream?,
         opts: processed_opts,
         default_timeout: default_timeout,
         request_options: %{json: ordered_body},
         private: private
       )}
    end
  end

  @spec prepare_object_request(module(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_object_request(provider_mod, model_spec, prompt, opts) do
    opts = object_options(provider_mod, model_spec, opts)
    prepare_chat_request(provider_mod, model_spec, prompt, opts)
  end

  defp object_options(provider_mod, model_spec, opts) do
    StructuredOutput.inject_tool(opts, model_spec,
      tool_choice: :for_model,
      provider_module: provider_mod
    )
  end

  @spec prepare_json_schema_object_request(module(), term(), term(), keyword(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_json_schema_object_request(provider_mod, model_spec, prompt, opts, options \\ []) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, opts} <-
           Options.normalize_namespaced_provider_options(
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
        |> Options.put_model_max_tokens_default(model,
          fallback: 4096,
          provider_module: provider_mod,
          operation: :object
        )
        |> Keyword.put(:operation, :object)

      prepare_chat_request(provider_mod, model, prompt, object_opts, options)
    end
  end

  @spec prepare_embedding_request(module(), term(), term(), keyword(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_embedding_request(provider_mod, model_spec, text, opts, config \\ []) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- maybe_validate_provider(provider_mod, model, config),
         opts_with_text = Keyword.merge(opts, text: text, operation: :embedding),
         {:ok, processed_opts} <-
           Options.process(provider_mod, :embedding, model, opts_with_text),
         {:ok, body} <-
           invoke_build_body(provider_mod, :embedding, model, text, processed_opts),
         {:ok, auth_headers} <-
           resolve_auth_headers(provider_mod, model, processed_opts, config) do
      ordered_body = ReqLLM.Schema.apply_property_ordering(body)

      headers =
        [{"content-type", "application/json"}] ++
          auth_headers ++ Keyword.get(config, :headers, [])

      base_url =
        Keyword.get(
          config,
          :base_url,
          Keyword.get(processed_opts, :base_url, provider_mod.default_base_url())
        )

      extra_private = Map.merge(%{text: text}, Keyword.get(config, :extra_private, %{}))

      private =
        HTTPRequest.base_private(provider_mod, model, :embedding, processed_opts, extra_private)

      {:ok,
       HTTPRequest.build(
         method: :post,
         base_url: base_url,
         url: Keyword.get(config, :path, "/embeddings"),
         headers: headers,
         opts: processed_opts,
         default_timeout: Keyword.get(config, :default_timeout, 30_000),
         request_options: %{json: ordered_body},
         private: private
       )}
    end
  end

  @spec prepare_transcription_request(module(), term(), binary(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_transcription_request(provider_mod, model_spec, audio_data, opts) do
    opts = Options.normalize_http_options!(opts)

    with {:ok, model} <- ReqLLM.model(model_spec) do
      endpoint = %{
        base_url: Keyword.get(opts, :base_url, provider_mod.default_base_url()),
        path: "/audio/transcriptions",
        provider_model_id: model.id,
        response_format: "verbose_json"
      }

      headers = [{"authorization", "Bearer " <> ReqLLM.Keys.get!(model, opts)}]

      {:ok,
       ReqLLM.Transcription.OpenAICompatible.build_request(
         provider_mod,
         model,
         audio_data,
         opts,
         endpoint,
         headers
       )}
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

  @spec prepare_speech_request(module(), term(), String.t(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_speech_request(provider_mod, model_spec, text, opts) do
    opts = Options.normalize_http_options!(opts)

    with {:ok, model} <- ReqLLM.model(model_spec) do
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

      headers =
        [{"content-type", "application/json"}]
        |> put_speech_authorization_header(credential)

      base_url = Keyword.get(opts, :base_url, provider_mod.default_base_url())

      private =
        HTTPRequest.base_private(provider_mod, model, :speech, opts, %{
          text: text,
          voice: voice,
          output_format: output_format
        })

      {:ok,
       HTTPRequest.build(
         method: :post,
         base_url: base_url,
         url: "/audio/speech",
         headers: headers,
         opts: opts,
         default_timeout: timeout,
         default_pool_timeout: true,
         request_options: %{json: body, decode_body: false},
         private: private
       )}
    end
  end

  defp maybe_validate_provider(provider_mod, model, config) do
    if Keyword.get(config, :validate_provider, true) do
      HTTPRequest.validate_provider(provider_mod, model)
    else
      :ok
    end
  end

  defp resolve_auth_headers(provider_mod, model, opts, config) do
    case provider_auth(provider_mod, config) do
      :none ->
        {:ok, []}

      :bearer ->
        {:ok, [{"authorization", "Bearer " <> ReqLLM.Keys.get!(model, opts)}]}

      {:bearer, api_key} when is_binary(api_key) ->
        {:ok, [{"authorization", "Bearer " <> api_key}]}

      :optional_bearer ->
        resolve_optional_bearer_headers(provider_mod, opts)

      auth_fn when is_function(auth_fn, 2) ->
        auth_fn.(model, opts)

      headers when is_list(headers) ->
        {:ok, headers}
    end
  end

  defp provider_auth(provider_mod, config) do
    case Keyword.fetch(config, :auth) do
      {:ok, auth} ->
        auth

      :error ->
        if function_exported?(provider_mod, :default_auth, 0) do
          provider_mod.default_auth()
        else
          :bearer
        end
    end
  end

  defp resolve_optional_bearer_headers(provider_mod, opts) do
    config_key = ReqLLM.Keys.config_key(provider_mod.provider_id())

    env_key =
      if function_exported?(provider_mod, :default_env_key, 0) do
        provider_mod.default_env_key()
      end

    with nil <- Keyword.get(opts, :api_key),
         nil <- Application.get_env(:req_llm, config_key),
         nil <- env_key && System.get_env(env_key) do
      {:ok, []}
    else
      key when is_binary(key) and byte_size(key) > 0 ->
        {:ok, [{"authorization", "Bearer " <> key}]}

      _other ->
        label =
          if function_exported?(provider_mod, :display_name, 0) do
            provider_mod.display_name()
          else
            inspect(provider_mod)
          end

        {:error, Parameter.exception(parameter: "#{label} API key must be non-empty")}
    end
  end

  defp invoke_build_body(provider_mod, operation, model, input, opts) do
    case provider_mod.build_body(operation, model, input, opts) do
      {:ok, body} when is_map(body) -> {:ok, body}
      {:error, _reason} = error -> error
      body when is_map(body) -> {:ok, body}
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

  defp put_speech_authorization_header(headers, :none), do: headers

  defp put_speech_authorization_header(headers, credential) do
    headers ++ [{"authorization", "Bearer " <> credential.token}]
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

  defp maybe_put_speech_provider_options(body, _other), do: body
end

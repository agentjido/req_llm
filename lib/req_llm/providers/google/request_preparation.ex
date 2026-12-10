defmodule ReqLLM.Providers.Google.RequestPreparation do
  @moduledoc false

  import ReqLLM.Providers.Google.ModelSupport, only: [imagen_model_id?: 1]

  import ReqLLM.Providers.Google.Options,
    only: [
      effective_base_url: 1,
      reject_interactions_for_operation: 2,
      reject_object_tools_before_gemini_3: 2,
      resolve_api_version: 1,
      use_header_auth?: 1,
      validate_no_prefill: 2,
      validate_version_feature_compat: 1
    ]

  alias ReqLLM.Providers.Google.InteractionsAPI

  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
      case mode do
        :interactions ->
          prepare_interactions_request(:chat, model, context, opts)

        :generate_content ->
          prepare_generate_content_chat(model, context, opts)
      end
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- reject_object_tools_before_gemini_3(model, opts) do
      case mode do
        :interactions ->
          with {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
            prepare_interactions_request(:object, model, context, opts)
          end

        :generate_content ->
          prepare_generate_content_object(model, prompt, opts)
      end
    end
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    opts_normalized =
      case Keyword.pop(opts, :dimensions) do
        {nil, rest} ->
          rest

        {dimensions_value, rest} ->
          provider_options = Keyword.get(rest, :provider_options, [])
          updated_provider_options = Keyword.put(provider_options, :dimensions, dimensions_value)
          Keyword.put(rest, :provider_options, updated_provider_options)
      end

    with :ok <- reject_interactions_for_operation(:embedding, opts_normalized),
         {:ok, model} <- ReqLLM.model(model_spec),
         opts_with_text = Keyword.merge(opts_normalized, text: text, operation: :embedding),
         {:ok, processed_opts0} <-
           ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Google,
             :embedding,
             model,
             opts_with_text
           ),
         :ok <- validate_version_feature_compat(processed_opts0) do
      processed_opts =
        Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      endpoint =
        if is_list(text),
          do: ":batchEmbedContents",
          else: ":embedContent"

      req_keys =
        ReqLLM.Providers.Google.supported_provider_options() ++
          [:context, :operation, :text, :stream, :model, :provider_options]

      timeout =
        Keyword.get(
          processed_opts,
          :receive_timeout,
          Application.get_env(:req_llm, :receive_timeout, 30_000)
        )

      request =
        Req.new(
          [
            url: "/models/#{model.id}#{endpoint}",
            method: :post,
            receive_timeout: timeout
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: processed_opts[:base_url]
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(:image, model_spec, prompt, opts) do
    with :ok <- reject_interactions_for_operation(:image, opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_image_n(model, opts),
         {:ok, context} <- image_context(prompt, opts),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts0} <-
           ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Google,
             :image,
             model,
             opts_with_context
           ),
         :ok <- validate_version_feature_compat(processed_opts0) do
      processed_opts =
        Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

      processed_opts =
        Keyword.put(processed_opts, :image_n_provided, Keyword.has_key?(opts, :n))

      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      timeout =
        Keyword.get(
          processed_opts,
          :receive_timeout,
          Application.get_env(:req_llm, :image_receive_timeout, 120_000)
        )

      req_keys =
        ReqLLM.Providers.Google.supported_provider_options() ++
          [
            :context,
            :operation,
            :model,
            :n,
            :size,
            :aspect_ratio,
            :output_format,
            :response_format,
            :quality,
            :style,
            :seed,
            :negative_prompt,
            :user,
            :provider_options,
            :base_url,
            :image_n_provided
          ]

      request =
        Req.new(
          [
            url: "/models/#{model.id}#{google_image_endpoint(model)}",
            method: :post,
            receive_timeout: timeout
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              operation: :image,
              model: model.id,
              context: context,
              base_url: processed_opts[:base_url]
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, opts} <-
           ReqLLM.Provider.Options.normalize_flat_provider_options(ReqLLM.Providers.Google, opts),
         {:ok, endpoint} <-
           ReqLLM.Evaluation.Execution.endpoint(model, ReqLLM.Providers.Google.base_url(), opts),
         :ok <- validate_decisions_protocol(model, opts),
         {:ok, api_key, _source} <- ReqLLM.Keys.get(model, opts),
         contract = Map.merge(model.execution.evaluate, endpoint),
         {:ok, request} <-
           ReqLLM.Evaluation.Protocol.prepare_request(
             model,
             input,
             opts,
             contract,
             {"x-goog-api-key", api_key}
           ) do
      request =
        if use_header_auth?(opts) do
          request
        else
          request
          |> Req.Request.delete_header("x-goog-api-key")
          |> Req.Request.merge_options(params: [key: api_key])
        end

      {:ok, request}
    else
      {:error, message} when is_binary(message) ->
        {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}

      {:error, _} = error ->
        error
    end
  end

  # Delegate all other operations to defaults (which will return appropriate errors)
  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(
      ReqLLM.Providers.Google,
      operation,
      model_spec,
      input,
      opts
    )
  end

  defp prepare_interactions_request(:chat, model, context, opts) do
    opts_with_context = Keyword.put(opts, :context, context)

    with {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Google,
             :chat,
             model,
             opts_with_context
           ) do
      InteractionsAPI.prepare_request(:chat, model, context, opts, processed_opts)
    end
  end

  defp prepare_interactions_request(:object, model, context, opts) do
    opts_with_context =
      opts
      |> Keyword.put(:context, context)
      |> Keyword.put(:operation, :object)

    with {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Google,
             :object,
             model,
             opts_with_context
           ) do
      InteractionsAPI.prepare_request(:object, model, context, opts, processed_opts)
    end
  end

  defp prepare_generate_content_chat(model, context, opts) do
    with :ok <- validate_no_prefill(model, context),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts0} <-
           ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Google,
             :chat,
             model,
             opts_with_context
           ),
         :ok <- validate_version_feature_compat(processed_opts0) do
      processed_opts =
        Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      endpoint =
        if processed_opts[:stream], do: ":streamGenerateContent", else: ":generateContent"

      req_keys =
        ReqLLM.Providers.Google.supported_provider_options() ++
          [:context, :operation, :text, :stream, :model, :provider_options, :tools, :tool_choice]

      base_params = if processed_opts[:stream], do: [alt: "sse"], else: []

      timeout =
        Keyword.get(
          processed_opts,
          :receive_timeout,
          Application.get_env(:req_llm, :receive_timeout, 30_000)
        )

      request =
        Req.new(
          [
            url: "/models/#{model.id}#{endpoint}",
            method: :post,
            params: base_params,
            receive_timeout: timeout
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: processed_opts[:base_url]
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  defp prepare_generate_content_object(model, prompt, opts) do
    with :ok <- reject_object_tools_before_gemini_3(model, opts),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         :ok <- validate_no_prefill(model, context) do
      opts_with_tokens =
        ReqLLM.Provider.Options.put_model_max_tokens_default(opts, model, fallback: 4096)

      opts_with_tokens =
        case Keyword.get(opts_with_tokens, :max_tokens) do
          tokens when is_integer(tokens) and tokens < 200 ->
            Keyword.put(opts_with_tokens, :max_tokens, 200)

          _tokens ->
            opts_with_tokens
        end

      opts_with_context =
        opts_with_tokens
        |> Keyword.put(:context, context)
        |> Keyword.put(:operation, :object)

      case ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Google,
             :object,
             model,
             opts_with_context
           ) do
        {:ok, processed_opts0} ->
          with :ok <- validate_version_feature_compat(processed_opts0) do
            processed_opts =
              Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

            http_opts = Keyword.get(processed_opts, :req_http_options, [])

            endpoint =
              if processed_opts[:stream], do: ":streamGenerateContent", else: ":generateContent"

            req_keys =
              ReqLLM.Providers.Google.supported_provider_options() ++
                [
                  :context,
                  :operation,
                  :compiled_schema,
                  :text,
                  :stream,
                  :model,
                  :provider_options,
                  :tools,
                  :tool_choice
                ]

            base_params = if processed_opts[:stream], do: [alt: "sse"], else: []

            timeout =
              Keyword.get(
                processed_opts,
                :receive_timeout,
                Application.get_env(:req_llm, :receive_timeout, 30_000)
              )

            request =
              Req.new(
                [
                  url: "/models/#{model.id}#{endpoint}",
                  method: :post,
                  params: base_params,
                  receive_timeout: timeout
                ] ++ http_opts
              )
              |> Req.Request.register_options(req_keys)
              |> Req.Request.merge_options(
                Keyword.take(processed_opts, req_keys) ++
                  [
                    model: model.id,
                    base_url: processed_opts[:base_url]
                  ]
              )
              |> attach(model, processed_opts)

            {:ok, request}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp validate_decisions_protocol(model, opts) do
    if model.execution.evaluate.wire_protocol == "google_decisions" and
         resolve_api_version(opts) in [nil, "v1beta"] do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: "Gemini evaluation requires the google_decisions protocol and v1beta API"
       )}
    end
  end

  defp image_context(prompt, opts) do
    case Keyword.get(opts, :context) do
      %ReqLLM.Context{} = context -> {:ok, context}
      _ -> ReqLLM.Context.normalize(prompt, opts)
    end
  end

  defp validate_image_n(%LLMDB.Model{} = model, opts) do
    if Keyword.has_key?(opts, :n) and image_n_forbidden?(model) do
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "n is not supported for gemini-2.5-flash-image or gemini-3-pro-image-preview; specify the image count in the prompt"
       )}
    else
      :ok
    end
  end

  defp image_n_forbidden?(%LLMDB.Model{provider: :google, id: id}) do
    id in ["gemini-2.5-flash-image", "gemini-3-pro-image-preview"]
  end

  defp image_n_forbidden?(_), do: false

  defp google_image_endpoint(%LLMDB.Model{id: id}) do
    if imagen_model_id?(id), do: ":predict", else: ":generateContent"
  end

  def attach(%Req.Request{} = request, model_input, user_opts) do
    %LLMDB.Model{} =
      model =
      case ReqLLM.model(model_input) do
        {:ok, m} -> m
        {:error, err} -> raise err
      end

    if model.provider != ReqLLM.Providers.Google.provider_id() do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    api_key = ReqLLM.Keys.get!(model, user_opts)

    req_opts = ReqLLM.Provider.Defaults.filter_req_opts(user_opts)

    auth_opts = if use_header_auth?(user_opts), do: [], else: [params: [key: api_key]]

    extra_option_keys =
      [
        :model,
        :compiled_schema,
        :temperature,
        :max_tokens,
        :app_referer,
        :app_title,
        :fixture,
        :tools,
        :tool_choice,
        :tool_call_id_compat,
        :n,
        :prompt,
        :size,
        :aspect_ratio,
        :output_format,
        :response_format,
        :json_repair,
        :quality,
        :style,
        :negative_prompt,
        :top_p,
        :top_k,
        :frequency_penalty,
        :presence_penalty,
        :seed,
        :stop,
        :user,
        :system_prompt,
        :reasoning_effort,
        :reasoning_token_budget,
        :telemetry_original_opts,
        :stream,
        :provider_options,
        :dimensions,
        :encoding_format,
        :google_api_type,
        :interactions_resume_id
      ] ++
        ReqLLM.Providers.Google.supported_provider_options()

    request
    |> Req.Request.register_options(extra_option_keys)
    |> Req.Request.merge_options(
      ReqLLM.Provider.Defaults.finch_option(request) ++
        [model: model.id] ++ auth_opts ++ req_opts
    )
    |> Req.Request.put_headers(
      if use_header_auth?(user_opts), do: [{"x-goog-api-key", api_key}], else: []
    )
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> Req.Request.prepend_request_steps(llm_encode_body: &ReqLLM.Providers.Google.encode_body/1)
    |> Req.Request.append_response_steps(
      llm_decode_response: &ReqLLM.Providers.Google.decode_response/1
    )
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
  end
end

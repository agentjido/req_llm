defmodule ReqLLM.Providers.Azure.RequestPreparation do
  @moduledoc false

  import ReqLLM.Providers.Azure,
    only: [decode_response: 1, provider_id: 0, supported_provider_options: 0]

  import ReqLLM.Providers.Azure.Auth,
    only: [build_auth_header: 3, get_anthropic_headers: 2, resolve_api_key: 3]

  import ReqLLM.Providers.Azure.Endpoints,
    only: [
      extract_azure_credentials: 2,
      get_chat_endpoint_path: 5,
      get_compact_endpoint_path: 2,
      get_embedding_endpoint_path: 3,
      get_evaluation_deployment_with_warning: 2,
      get_image_endpoint_path: 4,
      maybe_add_model_for_foundry: 3,
      resolve_base_url: 2,
      uses_v1_ga_format?: 1,
      validate_base_url!: 1
    ]

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [
      effective_model_id: 1,
      get_formatter: 2,
      get_model_family: 1,
      get_provider_option: 3,
      uses_responses_api?: 1,
      validate_embedding_model: 1,
      validate_image_model: 1
    ]

  import ReqLLM.Providers.Azure.Options,
    only: [
      disable_parallel_tool_calls: 2,
      maybe_clean_thinking_after_translation: 3,
      maybe_warn_service_tier: 3,
      validate_image_output_format: 1
    ]

  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  require Logger

  @evaluation_provider_schema Zoi.keyword(
                                [deployment: Zoi.string() |> Zoi.min(1)],
                                unrecognized_keys: :error
                              )

  @common_req_keys [:context, :operation, :text, :stream, :model, :provider_options, :deployment]

  def prepare_request(:chat, model_spec, prompt, opts) do
    do_prepare_chat_request(model_spec, prompt, opts)
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, opts} <-
           ReqLLM.Provider.Options.normalize_namespaced_provider_options(
             Azure,
             :object,
             model,
             opts
           ),
         {:ok, opts} <-
           ReqLLM.Provider.Options.normalize_flat_provider_options(Azure, opts) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)

      opts_for_object =
        opts
        |> ReqLLM.Provider.Options.put_model_max_tokens_default(model, fallback: 4096)
        |> Keyword.put(:operation, :object)

      case model_family do
        "claude" ->
          do_prepare_chat_request(model_spec, prompt, opts_for_object)

        _ ->
          compiled_schema = Keyword.fetch!(opts, :compiled_schema)

          strict_tool? =
            get_provider_option(opts, :openai_structured_output_mode, nil) == :tool_strict

          structured_output_tool =
            ReqLLM.Tool.new!(
              name: "structured_output",
              description: "Generate structured output matching the provided schema",
              parameter_schema: compiled_schema.schema,
              strict: strict_tool?,
              callback: fn _args -> {:ok, "structured output generated"} end
            )

          # Check if model supports forced tool choice (specific tool by name)
          # If not, fall back to "required" which just requires *some* tool call
          tool_choice =
            if get_in(model.capabilities, [:tools, :forced_choice]) == false do
              "required"
            else
              %{type: "function", function: %{name: "structured_output"}}
            end

          opts_with_tool =
            opts_for_object
            |> Keyword.update(:tools, [structured_output_tool], &[structured_output_tool | &1])
            |> Keyword.put(:tool_choice, tool_choice)
            |> disable_parallel_tool_calls(strict_tool?)

          do_prepare_chat_request(model_spec, prompt, opts_with_tool)
      end
    end
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    do_prepare_embedding_request(model_spec, text, opts)
  end

  def prepare_request(:image, model_spec, prompt, opts) do
    do_prepare_image_request(model_spec, prompt, opts)
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    do_prepare_evaluation_request(model_spec, input, opts)
  end

  def prepare_request(:compact, model_spec, context, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ensure_responses_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(context, opts),
         opts_with_context = compact_request_opts(model, context, opts),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(Azure, :compact, model, opts_with_context) do
      model_id = effective_model_id(model)
      http_opts = Keyword.get(opts, :req_http_options, [])
      {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts)
      path = get_compact_endpoint_path(api_version, base_url)

      body =
        Azure.ResponsesAPI.format_compact_request(model_id, context, processed_opts)
        |> maybe_add_model_for_foundry(deployment, base_url)

      req_keys = supported_provider_options() ++ @common_req_keys
      default_timeout = default_timeout_for_model(model_id, processed_opts)

      request =
        Req.new(
          [
            url: path,
            method: :post,
            json: body,
            receive_timeout: Keyword.get(processed_opts, :receive_timeout, default_timeout)
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++ [model: model.id, base_url: base_url]
        )
        |> Req.Request.put_private(:model, model)
        |> Req.Request.put_private(:formatter, Azure.ResponsesAPI)
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(Azure, operation, model_spec, input, opts)
  end

  defp do_prepare_evaluation_request(model_spec, %{state: state, questions: questions}, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, opts} <- ReqLLM.Provider.Options.normalize_flat_provider_options(Azure, opts),
         :ok <- validate_evaluation_options(opts),
         {:ok, endpoint} <-
           ReqLLM.Evaluation.Execution.endpoint(
             model,
             resolve_base_url("microsoft-decision", opts),
             opts
           ) do
      opts = Keyword.put(opts, :base_url, endpoint.base_url)
      base_url = resolve_base_url("microsoft-decision", opts)
      validate_base_url!(base_url)
      deployment = get_evaluation_deployment_with_warning(model, opts)
      {api_key, _option_keys} = resolve_api_key("microsoft-decision", model, opts)
      {header, value} = build_auth_header(api_key, "microsoft-decision", base_url)
      timeout = Keyword.get(opts, :receive_timeout, 30_000)
      http_opts = Keyword.get(opts, :req_http_options, [])

      request =
        Req.new(
          [
            url: ReqLLM.Evaluation.Execution.url(base_url, endpoint.path),
            base_url: base_url,
            method: :post,
            receive_timeout: timeout,
            json: %{
              model: deployment,
              state: state,
              questions: Codec.normalize_questions(questions)
            }
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options([:operation, :model])
        |> Req.Request.merge_options(operation: :evaluate, model: model.id)
        |> Req.Request.put_private(:model, model)
        |> Req.Request.put_header(header, value)
        |> ReqLLM.Step.Retry.attach(opts)
        |> ReqLLM.Step.Error.attach()
        |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
        |> ReqLLM.Step.Usage.attach(model)
        |> ReqLLM.Step.Telemetry.attach(model, opts)
        |> ReqLLM.Step.Fixture.maybe_attach(model, opts)

      {:ok, request}
    end
  rescue
    error in ReqLLM.Error.Invalid.Parameter ->
      {:error, error}

    error in ArgumentError ->
      {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: Exception.message(error))}
  end

  defp validate_evaluation_options(opts) do
    provider_options = Keyword.get(opts, :provider_options, [])

    case Zoi.parse(@evaluation_provider_schema, provider_options) do
      {:ok, _validated} ->
        :ok

      {:error, _errors} ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "Azure evaluation provider_options only accepts a non-empty deployment string"
         )}
    end
  end

  defp compact_request_opts(model, context, opts) do
    model_family = model |> effective_model_id() |> get_model_family()

    opts
    |> Keyword.put(:context, context)
    |> Keyword.put(:operation, :compact)
    |> Keyword.put(:base_url, resolve_base_url(model_family, opts))
  end

  defp ensure_responses_model(%LLMDB.Model{} = model) do
    if uses_responses_api?(model) do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "model: compact_context requires an Azure OpenAI Responses API model (wire protocol openai_responses), got #{effective_model_id(model)}"
       )}
    end
  end

  defp do_prepare_chat_request(model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)

      # Resolve base_url BEFORE Options.process so put_new_lazy won't inject placeholder
      resolved_base_url = resolve_base_url(model_family, opts)

      opts_with_context =
        opts
        |> Keyword.put(:context, context)
        |> Keyword.put(:base_url, resolved_base_url)

      http_opts = Keyword.get(opts, :req_http_options, [])

      {:ok, processed_opts} =
        ReqLLM.Provider.Options.process(Azure, :chat, model, opts_with_context)

      operation = opts[:operation] || :chat

      processed_opts =
        processed_opts
        |> maybe_clean_thinking_after_translation(model_family, operation)
        |> maybe_warn_service_tier(model_family, model_id)

      context =
        ReqLLM.ToolCallIdCompat.apply_context(
          Azure,
          operation,
          model,
          context,
          processed_opts
        )

      processed_opts = Keyword.put(processed_opts, :context, context)

      {api_version, deployment, base_url} =
        extract_azure_credentials(model, processed_opts)

      formatter = get_formatter(model_id, model)

      path = get_chat_endpoint_path(model_id, model, deployment, api_version, base_url)

      Logger.debug(
        "[Azure prepare_request] model_family=#{model_family}, base_url=#{base_url}, path=#{path}, formatter=#{inspect(formatter)}"
      )

      body =
        formatter.format_request(model_id, context, processed_opts)
        |> maybe_add_model_for_foundry(deployment, base_url)

      req_keys = supported_provider_options() ++ @common_req_keys
      default_timeout = default_timeout_for_model(model_id, processed_opts)

      request =
        Req.new(
          [
            url: path,
            method: :post,
            json: body,
            receive_timeout: Keyword.get(processed_opts, :receive_timeout, default_timeout)
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: base_url
            ]
        )
        |> Req.Request.put_private(:model, model)
        |> Req.Request.put_private(:formatter, formatter)
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  defp do_prepare_embedding_request(model_spec, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         model_id = effective_model_id(model),
         :ok <- validate_embedding_model(model_id) do
      model_family = get_model_family(model_id)

      # Resolve base_url BEFORE Options.process
      resolved_base_url = resolve_base_url(model_family, opts)

      opts_with_text =
        opts
        |> Keyword.merge(text: text, operation: :embedding)
        |> Keyword.put(:base_url, resolved_base_url)

      http_opts = Keyword.get(opts, :req_http_options, [])

      with {:ok, processed_opts} <-
             ReqLLM.Provider.Options.process(Azure, :embedding, model, opts_with_text) do
        {api_version, deployment, base_url} =
          extract_azure_credentials(model, processed_opts)

        formatter = get_formatter(model_id, model)

        path = get_embedding_endpoint_path(deployment, api_version, base_url)

        body =
          formatter.format_embedding_request(model_id, text, processed_opts)
          |> maybe_add_model_for_foundry(deployment, base_url)

        req_keys = supported_provider_options() ++ @common_req_keys

        request =
          Req.new(
            [
              url: path,
              method: :post,
              json: body,
              receive_timeout: Keyword.get(processed_opts, :receive_timeout, 30_000)
            ] ++ http_opts
          )
          |> Req.Request.register_options(req_keys)
          |> Req.Request.merge_options(
            Keyword.take(processed_opts, req_keys) ++
              [
                model: model.id,
                base_url: base_url
              ]
          )
          |> Req.Request.put_private(:model, model)
          |> Req.Request.put_private(:formatter, formatter)
          |> attach(model, processed_opts)

        {:ok, request}
      end
    end
  end

  defp do_prepare_image_request(model_spec, prompt_or_messages, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         model_id = effective_model_id(model),
         :ok <- validate_image_model(model_id),
         {:ok, context, prompt} <-
           ReqLLM.Images.OpenAICompatible.image_context(prompt_or_messages, opts),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_options(opts) do
      model_family = get_model_family(model_id)

      resolved_base_url = resolve_base_url(model_family, opts)

      opts_with_context =
        opts
        |> Keyword.put(:context, context)
        |> Keyword.put(:base_url, resolved_base_url)
        |> Keyword.put(:operation, :image)

      http_opts = Keyword.get(opts, :req_http_options, [])

      with {:ok, processed_opts} <-
             ReqLLM.Provider.Options.process(Azure, :image, model, opts_with_context),
           :ok <- validate_image_output_format(processed_opts),
           {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts),
           image_edit? = ReqLLM.Images.OpenAICompatible.image_edit?(processed_opts),
           kind = if(image_edit?, do: :edit, else: :generation),
           {:ok, path} <- get_image_endpoint_path(kind, deployment, api_version, base_url) do
        timeout =
          Keyword.get(
            processed_opts,
            :receive_timeout,
            Application.get_env(:req_llm, :image_receive_timeout, 120_000)
          )

        body_options =
          if image_edit? do
            parts =
              processed_opts
              |> Keyword.merge(prompt: prompt, model: deployment)
              |> ReqLLM.Images.OpenAICompatible.edit_image_form_multipart()

            parts =
              if uses_v1_ga_format?(base_url), do: parts, else: Keyword.delete(parts, :model)

            [form_multipart: parts]
          else
            body =
              processed_opts
              |> Keyword.merge(prompt: prompt, model: model_id)
              |> ReqLLM.Images.OpenAICompatible.build_generation_body()
              |> Map.delete("model")
              |> maybe_add_model_for_foundry(deployment, base_url)

            [json: body]
          end

        req_keys =
          (supported_provider_options() ++
             @common_req_keys ++ ReqLLM.Images.OpenAICompatible.request_option_keys())
          |> Enum.uniq()

        request =
          Req.new(
            [url: path, method: :post, receive_timeout: timeout] ++
              body_options ++
              ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
          )
          |> Req.Request.register_options(req_keys)
          |> Req.Request.merge_options(
            Keyword.take(processed_opts, req_keys) ++
              [
                model: model.id,
                base_url: base_url,
                operation: :image,
                prompt: prompt,
                context: context
              ]
          )
          |> Req.Request.put_private(:model, model)
          |> attach(model, processed_opts)

        {:ok, request}
      end
    end
  end

  def attach(request, model_input, user_opts) do
    {:ok, %LLMDB.Model{} = model} = ReqLLM.model(model_input)

    if model.provider != provider_id() do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    model_id = effective_model_id(model)
    model_family = get_model_family(model_id)

    {api_key, extra_option_keys} = resolve_api_key(model_family, model, user_opts)
    extra_headers = get_anthropic_headers(model_id, user_opts)
    base_url = resolve_base_url(model_family, user_opts)
    {auth_header_name, auth_header_value} = build_auth_header(api_key, model_family, base_url)

    registered_option_keys =
      (ReqLLM.Provider.Defaults.extra_option_keys(Azure) ++
         extra_option_keys ++ [:deployment])
      |> Enum.uniq()

    request
    |> ReqLLM.Provider.Utils.maybe_put_json_content_type()
    |> Req.Request.put_header(auth_header_name, auth_header_value)
    |> then(fn req ->
      Enum.reduce(extra_headers, req, fn {key, value}, acc ->
        Req.Request.put_header(acc, key, value)
      end)
    end)
    |> Req.Request.register_options(registered_option_keys)
    |> Req.Request.merge_options(ReqLLM.Provider.Defaults.finch_option(request) ++ user_opts)
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> ReqLLM.Step.Error.attach()
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
  end

  # Computes the default timeout based on model capabilities.
  # Reasoning/thinking models get longer timeouts (120-180s) than standard models (30s).
  defp default_timeout_for_model(model_id, opts) do
    model_family = get_model_family(model_id)

    has_thinking =
      Keyword.has_key?(opts, :thinking) ||
        get_in(opts, [:provider_options, :thinking]) ||
        get_in(opts, [:provider_options, :additional_model_request_fields, :thinking])

    reasoning_effort =
      opts[:reasoning_effort] || get_in(opts, [:provider_options, :reasoning_effort])

    cond do
      model_family == "claude" && (has_thinking || reasoning_effort) -> 180_000
      model_family in ["o1", "o3", "o4"] && reasoning_effort -> 180_000
      model_family in ["o1", "o3", "o4"] -> 120_000
      model_family in ["deepseek", "mai-ds"] -> 120_000
      AdapterHelpers.gpt5_model?(model_id) -> 120_000
      true -> 30_000
    end
  end
end

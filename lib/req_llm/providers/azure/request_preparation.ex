defmodule ReqLLM.Providers.Azure.RequestPreparation do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]
  import ReqLLM.Providers.Azure, only: [provider_id: 0]

  import ReqLLM.Providers.Azure.Auth,
    only: [put_anthropic_headers: 3, put_auth_header: 4, resolve_api_key: 3]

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

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  require Logger

  @evaluation_provider_schema Zoi.keyword(
                                [deployment: Zoi.string() |> Zoi.min(1)],
                                unrecognized_keys: :error
                              )

  @transport_option_keys [
    :total_timeout,
    :max_retries,
    :retry_statuses,
    :retry,
    :retry_delay,
    :on_retry,
    :pool_timeout,
    :request_timeout,
    :pool_strategy,
    :receive_timeout,
    :telemetry_context
  ]

  @hook_keys [:before_attempt, :on_finch_request, :post_decode]

  @spec prepare_request(atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(:chat, model_spec, prompt, opts) do
    do_prepare_chat_request(model_spec, prompt, opts)
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         {:ok, opts} <-
           Options.normalize_namespaced_provider_options(Azure, :object, model, opts),
         {:ok, opts} <- Options.normalize_flat_provider_options(Azure, opts) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)

      opts_for_object =
        opts
        |> Options.put_model_max_tokens_default(model, fallback: 4096)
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
    if Keyword.get(opts, :stream, false) == true do
      do_prepare_image_stream_request(model_spec, prompt, opts)
    else
      do_prepare_image_request(model_spec, prompt, opts)
    end
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    do_prepare_evaluation_request(model_spec, input, opts)
  end

  def prepare_request(:compact, model_spec, context, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         :ok <- ensure_responses_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(context, opts),
         opts_with_context = compact_request_opts(model, context, opts),
         {:ok, processed_opts} <- Options.process(Azure, :compact, model, opts_with_context) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)
      {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts)
      path = get_compact_endpoint_path(api_version, base_url)
      {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)

      body =
        model_id
        |> Azure.ResponsesAPI.format_compact_request(
          context,
          Keyword.put(processed_opts, :req_llm_model, model)
        )
        |> maybe_add_model_for_foundry(deployment, base_url)
        |> ReqLLM.Schema.apply_property_ordering()

      default_timeout = default_timeout_for_model(model_id, processed_opts)

      {:ok,
       build_azure_request(
         %{
           model: model,
           model_id: model_id,
           model_family: model_family,
           base_url: base_url,
           path: path,
           api_key: api_key,
           body_options: %{json: body},
           default_timeout: default_timeout
         },
         processed_opts,
         %{
           operation: :compact,
           context: context,
           formatter: Azure.ResponsesAPI,
           deployment: deployment
         }
       )}
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(Azure, operation, model_spec, input, opts)
  end

  defp do_prepare_evaluation_request(model_spec, %{state: state, questions: questions}, opts) do
    opts = Options.normalize_http_options!(opts)

    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         {:ok, opts} <- Options.normalize_flat_provider_options(Azure, opts),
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
      timeout = Keyword.get(opts, :receive_timeout, 30_000)
      http_options = extract_http_options(opts)

      body = %{
        model: deployment,
        state: state,
        questions: Codec.normalize_questions(questions)
      }

      request_options =
        opts
        |> build_transport_options(http_options, timeout)
        |> Map.put_new(:pool_timeout, timeout)
        |> Map.put(:json, body)

      private = %{
        model: model,
        req_llm_model: model,
        operation: :evaluate,
        deployment: deployment,
        options: opts,
        provider_mod: Azure,
        telemetry_original_opts: Keyword.get(opts, :telemetry_original_opts),
        req_llm_pricing_context: Keyword.get(opts, :pricing_context),
        fixture: Keyword.get(opts, :fixture)
      }

      request =
        Request.new(
          method: :post,
          url: ReqLLM.Evaluation.Execution.url(base_url, endpoint.path),
          base_url: base_url,
          before_attempt: Map.get(http_options, :before_attempt),
          on_finch_request:
            Keyword.get(opts, :on_finch_request) || Map.get(http_options, :on_finch_request),
          post_decode: Map.get(http_options, :post_decode),
          options: request_options,
          private: private
        )
        |> ReqLLM.Provider.Utils.maybe_put_json_content_type()
        |> put_auth_header(api_key, "microsoft-decision", base_url)
        |> Request.put_headers(extract_custom_headers(http_options))

      {:ok, request}
    end
  rescue
    error in Parameter ->
      {:error, error}

    error in ArgumentError ->
      {:error, Parameter.exception(parameter: Exception.message(error))}
  end

  defp validate_evaluation_options(opts) do
    provider_options = Keyword.get(opts, :provider_options, [])

    case Zoi.parse(@evaluation_provider_schema, provider_options) do
      {:ok, _validated} ->
        :ok

      {:error, _errors} ->
        {:error,
         Parameter.exception(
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
       Parameter.exception(
         parameter:
           "model: compact_context requires an Azure OpenAI Responses API model (wire protocol openai_responses), got #{effective_model_id(model)}"
       )}
    end
  end

  defp do_prepare_chat_request(model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)
      stream? = Keyword.get(opts, :stream, false) == true
      operation = opts[:operation] || :chat
      resolved_base_url = resolve_base_url(model_family, opts)

      opts_to_process =
        opts
        |> prepare_stream_opts(stream?)
        |> Keyword.put(:context, context)
        |> Keyword.put(:base_url, resolved_base_url)

      with {:ok, processed_opts} <-
             Options.process(Azure, operation, model, opts_to_process) do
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

        {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)
        formatter = get_formatter(model_id, model)
        path = get_chat_endpoint_path(model_id, model, deployment, api_version, base_url)

        Logger.debug(
          "[Azure prepare_request] model_family=#{model_family}, base_url=#{base_url}, path=#{path}, formatter=#{inspect(formatter)}"
        )

        formatter_opts =
          processed_opts
          |> Keyword.put(:req_llm_model, model)
          |> maybe_put_stream_opt(stream?)

        body =
          formatter.format_request(model_id, context, formatter_opts)
          |> maybe_add_model_for_foundry(deployment, base_url)
          |> ReqLLM.Schema.apply_property_ordering()

        default_timeout = default_timeout_for_model(model_id, processed_opts)

        {:ok,
         build_azure_request(
           %{
             model: model,
             model_id: model_id,
             model_family: model_family,
             base_url: base_url,
             path: path,
             api_key: api_key,
             body_options: %{json: body},
             default_timeout: default_timeout
           },
           processed_opts,
           %{
             operation: operation,
             context: context,
             formatter: formatter,
             deployment: deployment,
             stream: stream?
           }
         )}
      end
    end
  end

  defp do_prepare_embedding_request(model_spec, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         model_id = effective_model_id(model),
         :ok <- validate_embedding_model(model_id) do
      model_family = get_model_family(model_id)
      resolved_base_url = resolve_base_url(model_family, opts)

      opts_with_text =
        opts
        |> Keyword.merge(text: text, operation: :embedding)
        |> Keyword.put(:base_url, resolved_base_url)

      with {:ok, processed_opts} <-
             Options.process(Azure, :embedding, model, opts_with_text) do
        {api_version, deployment, base_url} =
          extract_azure_credentials(model, processed_opts)

        {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)
        formatter = get_formatter(model_id, model)
        path = get_embedding_endpoint_path(deployment, api_version, base_url)

        body =
          formatter.format_embedding_request(model_id, text, processed_opts)
          |> maybe_add_model_for_foundry(deployment, base_url)
          |> ReqLLM.Schema.apply_property_ordering()

        {:ok,
         build_azure_request(
           %{
             model: model,
             model_id: model_id,
             model_family: model_family,
             base_url: base_url,
             path: path,
             api_key: api_key,
             body_options: %{json: body},
             default_timeout: 30_000
           },
           processed_opts,
           %{
             operation: :embedding,
             text: text,
             formatter: formatter,
             deployment: deployment
           }
         )}
      end
    end
  end

  defp do_prepare_image_request(model_spec, prompt_or_messages, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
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

      with {:ok, processed_opts} <- Options.process(Azure, :image, model, opts_with_context),
           :ok <- validate_image_output_format(processed_opts),
           {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts),
           image_edit? = ReqLLM.Images.OpenAICompatible.image_edit?(processed_opts),
           kind = if(image_edit?, do: :edit, else: :generation),
           {:ok, path} <- get_image_endpoint_path(kind, deployment, api_version, base_url) do
        {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)

        default_timeout =
          Application.get_env(:req_llm, :image_receive_timeout, 120_000)

        body_opts =
          if image_edit? do
            parts =
              processed_opts
              |> Keyword.merge(prompt: prompt, model: deployment)
              |> ReqLLM.Images.OpenAICompatible.edit_image_form_multipart()

            parts =
              if uses_v1_ga_format?(base_url), do: parts, else: Keyword.delete(parts, :model)

            %{form_multipart: parts}
          else
            body =
              processed_opts
              |> Keyword.merge(prompt: prompt, model: model_id)
              |> ReqLLM.Images.OpenAICompatible.build_generation_body()
              |> Map.delete("model")
              |> maybe_add_model_for_foundry(deployment, base_url)

            %{json: body}
          end

        pool_timeout = Keyword.get(processed_opts, :receive_timeout, default_timeout)

        {:ok,
         build_azure_request(
           %{
             model: model,
             model_id: model_id,
             model_family: model_family,
             base_url: base_url,
             path: path,
             api_key: api_key,
             body_options: Map.put(body_opts, :pool_timeout, pool_timeout),
             default_timeout: default_timeout
           },
           processed_opts,
           %{
             operation: :image,
             prompt: prompt,
             context: context,
             deployment: deployment
           }
         )}
      end
    end
  end

  defp do_prepare_image_stream_request(model_spec, prompt_or_context, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         model_id = effective_model_id(model),
         :ok <- validate_image_model(model_id),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_options(opts),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_stream_options(opts),
         {:ok, context, prompt} <- resolve_image_stream_context(prompt_or_context, opts) do
      model_family = get_model_family(model_id)
      resolved_base_url = resolve_base_url(model_family, opts)

      opts_to_process =
        opts
        |> prepare_stream_opts(true)
        |> Keyword.merge(
          context: context,
          operation: :image,
          stream: true,
          base_url: resolved_base_url
        )

      with {:ok, processed_opts} <- Options.process(Azure, :image, model, opts_to_process),
           :ok <- validate_image_output_format(processed_opts),
           {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts),
           {:ok, path} <-
             get_image_endpoint_path(:generation, deployment, api_version, base_url) do
        {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)

        body =
          processed_opts
          |> ReqLLM.Images.OpenAICompatible.stream_generation_body(prompt, model_id)
          |> Map.delete("model")
          |> maybe_add_model_for_foundry(deployment, base_url)

        default_timeout =
          Application.get_env(:req_llm, :image_receive_timeout, 120_000)

        {:ok,
         build_azure_request(
           %{
             model: model,
             model_id: model_id,
             model_family: model_family,
             base_url: base_url,
             path: path,
             api_key: api_key,
             body_options: %{json: body},
             default_timeout: default_timeout
           },
           processed_opts,
           %{
             operation: :image,
             prompt: prompt,
             context: context,
             deployment: deployment,
             stream: true
           }
         )}
      end
    end
  end

  defp resolve_image_stream_context(%ReqLLM.Context{} = context, _opts) do
    with {:ok, prompt} <- ReqLLM.Images.OpenAICompatible.prompt_from_context(context) do
      {:ok, context, prompt}
    end
  end

  defp resolve_image_stream_context(prompt_or_messages, opts) do
    ReqLLM.Images.OpenAICompatible.image_context(prompt_or_messages, opts)
  end

  defp build_azure_request(
         %{
           model: model,
           model_id: model_id,
           model_family: model_family,
           base_url: base_url,
           path: path,
           api_key: api_key,
           body_options: body_options,
           default_timeout: default_timeout
         },
         opts,
         extra_private
       ) do
    stream? = Map.get(extra_private, :stream, false) == true
    http_options = extract_http_options(opts)

    request_options =
      opts
      |> build_transport_options(http_options, default_timeout)
      |> Map.merge(body_options)

    private =
      %{
        model: model,
        req_llm_model: model,
        options: opts,
        provider_mod: Azure,
        telemetry_original_opts: Keyword.get(opts, :telemetry_original_opts),
        req_llm_pricing_context: Keyword.get(opts, :pricing_context),
        fixture: Keyword.get(opts, :fixture)
      }
      |> Map.merge(extra_private)

    Request.new(
      method: :post,
      base_url: base_url,
      url: path,
      before_attempt: Map.get(http_options, :before_attempt),
      on_finch_request:
        Keyword.get(opts, :on_finch_request) || Map.get(http_options, :on_finch_request),
      post_decode: Map.get(http_options, :post_decode),
      options: request_options,
      private: private
    )
    |> ReqLLM.Provider.Utils.maybe_put_json_content_type()
    |> put_auth_header(api_key, model_family, base_url)
    |> put_anthropic_headers(model_id, opts)
    |> maybe_put_accept_sse(stream?)
    |> Request.put_headers(extract_custom_headers(http_options))
  end

  defp validate_provider_model(%LLMDB.Model{provider: provider}) do
    if provider == provider_id() do
      :ok
    else
      {:error, InvalidProvider.exception(provider: provider)}
    end
  end

  defp prepare_stream_opts(opts, true) do
    opts
    |> Options.strip_stream_request_options()
    |> Keyword.delete(:finch_name)
    |> Keyword.put(:stream, true)
  end

  defp prepare_stream_opts(opts, false), do: opts

  defp maybe_put_stream_opt(opts, true), do: Keyword.put(opts, :stream, true)
  defp maybe_put_stream_opt(opts, false), do: opts

  defp maybe_put_accept_sse(request, true),
    do: Request.put_header(request, "accept", "text/event-stream")

  defp maybe_put_accept_sse(request, false), do: request

  defp extract_http_options(opts) do
    opts
    |> Keyword.get(:http_options, [])
    |> Map.new()
  end

  defp build_transport_options(opts, http_options, default_timeout) do
    top_level = opts |> Keyword.take(@transport_option_keys) |> Map.new()
    cleaned_http = Map.drop(http_options, [:headers | @hook_keys])

    %{receive_timeout: default_timeout}
    |> Map.merge(top_level)
    |> Map.merge(cleaned_http)
  end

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

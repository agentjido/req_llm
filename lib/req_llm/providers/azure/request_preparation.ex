defmodule ReqLLM.Providers.Azure.RequestPreparation do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]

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
  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Images.OpenAICompatible, as: Images
  alias ReqLLM.Provider.HTTPRequest, as: ProviderRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  require Logger

  @evaluation_provider_schema Zoi.keyword(
                                [deployment: Zoi.string() |> Zoi.min(1)],
                                unrecognized_keys: :error
                              )

  @spec prepare_request(atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(operation, model_spec, prompt, opts) when operation in [:chat, :object] do
    prepare_generation(operation, model_spec, prompt, opts, nil)
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    do_prepare_embedding_request(model_spec, text, opts)
  end

  def prepare_request(:image, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ProviderRequest.validate_provider(Azure, model),
         model_id = effective_model_id(model),
         :ok <- validate_image_model(model_id) do
      prepare_image_request(
        model,
        model_id,
        prompt,
        opts,
        Keyword.get(opts, :stream, false) == true
      )
    end
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    do_prepare_evaluation_request(model_spec, input, opts)
  end

  def prepare_request(:compact, model_spec, context, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ProviderRequest.validate_provider(Azure, model),
         :ok <- ensure_responses_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(context, opts),
         opts_with_context = compact_request_opts(model, context, opts),
         {:ok, processed_opts} <- Options.process(Azure, :compact, model, opts_with_context) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)
      {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts)
      path = get_compact_endpoint_path(api_version, base_url)
      target = request_target(model, model_id, model_family, base_url, processed_opts)

      body =
        model_id
        |> Azure.ResponsesAPI.format_compact_request(
          context,
          Keyword.put(processed_opts, :req_llm_model, model)
        )
        |> maybe_add_model_for_foundry(deployment, base_url)
        |> ReqLLM.Schema.apply_property_ordering()

      default_timeout = default_timeout_for_model(model_id, model_family, processed_opts)

      {:ok,
       build_azure_request(target, path, %{json: body}, default_timeout, %{
         operation: :compact,
         context: context,
         formatter: Azure.ResponsesAPI,
         deployment: deployment
       })}
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(Azure, operation, model_spec, input, opts)
  end

  defp do_prepare_evaluation_request(model_spec, %{state: state, questions: questions}, opts) do
    opts = Options.normalize_http_options!(opts)

    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ProviderRequest.validate_provider(Azure, model),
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
      http_options = ProviderRequest.extract_http_options(opts)

      body = %{
        model: deployment,
        state: state,
        questions: Codec.normalize_questions(questions)
      }

      request =
        ProviderRequest.build(
          url: ReqLLM.Evaluation.Execution.url(base_url, endpoint.path),
          base_url: base_url,
          opts: opts,
          http_options: http_options,
          default_timeout: timeout,
          default_pool_timeout: true,
          request_options: %{json: body},
          append_custom_headers: false,
          private:
            ProviderRequest.base_private(Azure, model, :evaluate, opts, %{deployment: deployment})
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

  @doc false
  def prepare_planned_request(plan, prompt) do
    prepare_generation(plan.operation, plan.model, prompt, plan.options, plan)
  end

  defp prepare_generation(:chat, model_spec, prompt, opts, plan) do
    do_prepare_chat_request(model_spec, prompt, opts, plan)
  end

  defp prepare_generation(:object, model_spec, prompt, opts, plan) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ProviderRequest.validate_provider(Azure, model),
         {:ok, opts} <- object_options(plan, model, opts) do
      model_id = effective_model_id(model)
      model_family = get_model_family(model_id)

      opts_for_object =
        opts
        |> Options.put_model_max_tokens_default(model, fallback: 4096)
        |> Keyword.put(:operation, :object)

      case model_family do
        "claude" ->
          do_prepare_chat_request(model_spec, prompt, opts_for_object, plan)

        _ ->
          compiled_schema = Keyword.fetch!(opts, :compiled_schema)

          strict_tool? =
            get_provider_option(opts, :openai_structured_output_mode, nil) == :tool_strict

          opts_with_tool =
            opts_for_object
            |> ReqLLM.Provider.StructuredOutput.put_function_tool(compiled_schema,
              strict: strict_tool?,
              tool_choice: ReqLLM.Provider.StructuredOutput.tool_choice_for_model(model)
            )
            |> disable_parallel_tool_calls(strict_tool?)

          plan = Options.object_plan(plan, opts_with_tool, :object)
          do_prepare_chat_request(model_spec, prompt, opts_with_tool, plan)
      end
    end
  end

  defp object_options(plan, model, opts) do
    if Options.Namespace.resolved?(plan, Azure, :object, model, opts) do
      {:ok, opts}
    else
      with {:ok, opts} <-
             Options.normalize_namespaced_provider_options(Azure, :object, model, opts) do
        Options.normalize_flat_provider_options(Azure, opts)
      end
    end
  end

  defp do_prepare_chat_request(model_spec, prompt, opts, plan) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ProviderRequest.validate_provider(Azure, model),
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
             Options.process(Azure, operation, model, opts_to_process, plan) do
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

        target = request_target(model, model_id, model_family, base_url, processed_opts)
        formatter = if plan, do: plan.stream_decoder, else: get_formatter(model_id, model)
        path = get_chat_endpoint_path(model_id, formatter, deployment, api_version, base_url)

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

        default_timeout = default_timeout_for_model(model_id, model_family, processed_opts)

        {:ok,
         build_azure_request(target, path, %{json: body}, default_timeout, %{
           operation: operation,
           context: context,
           formatter: formatter,
           deployment: deployment,
           stream: stream?
         })}
      end
    end
  end

  defp do_prepare_embedding_request(model_spec, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ProviderRequest.validate_provider(Azure, model),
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

        target = request_target(model, model_id, model_family, base_url, processed_opts)
        formatter = get_formatter(model_id, model)
        path = get_embedding_endpoint_path(deployment, api_version, base_url)

        body =
          formatter.format_embedding_request(model_id, text, processed_opts)
          |> maybe_add_model_for_foundry(deployment, base_url)
          |> ReqLLM.Schema.apply_property_ordering()

        {:ok,
         build_azure_request(target, path, %{json: body}, 30_000, %{
           operation: :embedding,
           text: text,
           formatter: formatter,
           deployment: deployment
         })}
      end
    end
  end

  defp prepare_image_request(model, model_id, input, opts, stream?) do
    with {:ok, context, prompt} <- image_input(input, opts, stream?),
         family = get_model_family(model_id),
         base = resolve_base_url(family, opts),
         options = image_options(opts, context, base, stream?),
         {:ok, processed} <- Options.process(Azure, :image, model, options),
         :ok <- validate_image_output_format(processed),
         {version, deployment, base_url} = extract_azure_credentials(model, processed),
         kind = if(not stream? and Images.image_edit?(processed), do: :edit, else: :generation),
         {:ok, path} <- get_image_endpoint_path(kind, deployment, version, base_url) do
      target = request_target(model, model_id, family, base_url, processed)
      private = %{operation: :image, prompt: prompt, context: context, deployment: deployment}
      timeout = Application.get_env(:req_llm, :image_receive_timeout, 120_000)
      body = image_body(target, prompt, deployment, kind, stream?)

      if stream? do
        {:ok, build_azure_request(target, path, body, timeout, Map.put(private, :stream, true))}
      else
        pool_timeout = Keyword.get(processed, :receive_timeout, timeout)

        {:ok,
         build_azure_request(
           target,
           path,
           Map.put(body, :pool_timeout, pool_timeout),
           timeout,
           private
         )}
      end
    end
  end

  defp image_input(input, opts, true) do
    with :ok <- Images.validate_options(opts),
         :ok <- Images.validate_stream_options(opts) do
      resolve_image_stream_context(input, opts)
    end
  end

  defp image_input(input, opts, false) do
    with {:ok, _, _} = result <- Images.image_context(input, opts),
         :ok <- Images.validate_options(opts),
         do: result
  end

  defp image_options(opts, context, base, true) do
    opts
    |> prepare_stream_opts(true)
    |> Keyword.merge(context: context, operation: :image, stream: true, base_url: base)
  end

  defp image_options(opts, context, base, false) do
    opts
    |> Keyword.put(:context, context)
    |> Keyword.put(:base_url, base)
    |> Keyword.put(:operation, :image)
  end

  defp image_body(target, prompt, deployment, :edit, _) do
    parts =
      target.opts
      |> Keyword.merge(prompt: prompt, model: deployment)
      |> Images.edit_image_form_multipart()

    %{
      form_multipart:
        if(uses_v1_ga_format?(target.base_url), do: parts, else: Keyword.delete(parts, :model))
    }
  end

  defp image_body(target, prompt, deployment, :generation, stream?) do
    body =
      if stream? do
        Images.stream_generation_body(target.opts, prompt, target.model_id)
      else
        target.opts
        |> Keyword.merge(prompt: prompt, model: target.model_id)
        |> Images.build_generation_body()
      end

    %{
      json:
        body |> Map.delete("model") |> maybe_add_model_for_foundry(deployment, target.base_url)
    }
  end

  defp resolve_image_stream_context(%ReqLLM.Context{} = context, _opts) do
    with {:ok, prompt} <- Images.prompt_from_context(context) do
      {:ok, context, prompt}
    end
  end

  defp resolve_image_stream_context(prompt_or_messages, opts) do
    Images.image_context(prompt_or_messages, opts)
  end

  defp request_target(model, model_id, family, base_url, opts) do
    {api_key, _extra_option_keys} = resolve_api_key(family, model, opts)

    %{
      model: model,
      model_id: model_id,
      family: family,
      base_url: base_url,
      api_key: api_key,
      opts: opts
    }
  end

  defp build_azure_request(target, path, body_options, default_timeout, extra_private) do
    opts = target.opts
    stream? = Map.get(extra_private, :stream, false) == true
    http_options = ProviderRequest.extract_http_options(opts)

    ProviderRequest.build(
      base_url: target.base_url,
      url: path,
      opts: opts,
      http_options: http_options,
      request_options: body_options,
      default_timeout: default_timeout,
      append_custom_headers: false,
      private:
        ProviderRequest.base_private(
          Azure,
          target.model,
          extra_private.operation,
          opts,
          extra_private
        )
    )
    |> ReqLLM.Provider.Utils.maybe_put_json_content_type()
    |> put_auth_header(target.api_key, target.family, target.base_url)
    |> put_anthropic_headers(target.model_id, opts)
    |> maybe_put_accept_sse(stream?)
    |> Request.put_headers(extract_custom_headers(http_options))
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

  defp default_timeout_for_model(model_id, model_family, opts) do
    thinking =
      Keyword.has_key?(opts, :thinking) ||
        get_in(opts, [:provider_options, :thinking]) ||
        get_in(opts, [:provider_options, :additional_model_request_fields, :thinking])

    reasoning_effort =
      opts[:reasoning_effort] || get_in(opts, [:provider_options, :reasoning_effort])

    family_timeout(model_family, model_id, thinking, reasoning_effort)
  end

  defp family_timeout(model_family, model_id, thinking, reasoning_effort) do
    case model_family do
      "claude" when thinking not in [false, nil] or reasoning_effort not in [false, nil] ->
        180_000

      family when family in ["o1", "o3", "o4"] ->
        if reasoning_effort, do: 180_000, else: 120_000

      family when family in ["deepseek", "mai-ds"] ->
        120_000

      _ ->
        if AdapterHelpers.gpt5_model?(model_id), do: 120_000, else: 30_000
    end
  end
end

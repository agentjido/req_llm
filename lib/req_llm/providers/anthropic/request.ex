defmodule ReqLLM.Providers.Anthropic.Request do
  @moduledoc false

  import ReqLLM.Providers.Anthropic,
    only: [
      base_url: 0,
      decode_response: 1,
      encode_body: 1,
      supported_provider_options: 0
    ]

  import ReqLLM.Providers.Anthropic.Headers,
    only: [
      build_beta_headers: 2,
      build_request_headers: 2,
      get_anthropic_version: 1,
      put_auth_headers: 2,
      put_beta_header: 3,
      resolve_credential: 2
    ]

  import ReqLLM.Providers.Anthropic.RequestBody, only: [build_request_body: 3]
  import ReqLLM.Providers.Anthropic.Shared, only: [get_api_model_id: 1, get_option: 3]

  import ReqLLM.Providers.Anthropic.StructuredOutput,
    only: [
      determine_output_mode: 2,
      prepare_json_schema_request: 4,
      prepare_strict_tool_request: 4,
      validate_object_context: 1
    ]

  import ReqLLM.Providers.Anthropic.Subscription,
    only: [
      add_subscription_beta_query: 2,
      claude_subscription?: 2,
      put_subscription_beta_param: 3,
      put_subscription_headers: 3,
      shape_subscription_body: 2
    ]

  @req_keys ~w(
    context operation text stream model provider_options
  )a

  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         operation = Keyword.get(opts, :operation, :chat),
         {:ok, plan} <- plan_declared_request(model, operation, context, opts),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(
             ReqLLM.Providers.Anthropic,
             :chat,
             model,
             opts_with_context
           ) do
      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      req_keys = supported_provider_options() ++ @req_keys

      default_timeout =
        if Keyword.has_key?(processed_opts, :thinking) do
          Application.get_env(:req_llm, :thinking_timeout, 300_000)
        else
          Application.get_env(:req_llm, :receive_timeout, 120_000)
        end

      timeout = Keyword.get(processed_opts, :receive_timeout, default_timeout)

      base_url = Keyword.get(processed_opts, :base_url, base_url())

      request =
        Req.new(
          [
            base_url: base_url,
            url: request_path(plan),
            method: :post,
            receive_timeout: timeout
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++ [model: get_api_model_id(model)]
        )
        |> attach(model, processed_opts)
        |> Req.Request.put_private(:req_llm_request_plan, request_plan_metadata(plan))

      {:ok, request}
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)
    {:ok, model} = ReqLLM.model(model_spec)

    with :ok <- validate_object_context(prompt) do
      mode = determine_output_mode(model, opts)

      case mode do
        :json_schema ->
          prepare_json_schema_request(model_spec, prompt, compiled_schema, opts)

        :tool_strict ->
          prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts)
      end
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    supported_operations = [:chat, :object]

    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(ReqLLM.Providers.Anthropic)}. Supported operations: #{inspect(supported_operations)}"
     )}
  end

  def attach(request, model, user_opts) do
    # Validate provider compatibility
    if model.provider != :anthropic do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    credential = resolve_credential(model, user_opts)
    extra_option_keys = ReqLLM.Provider.Defaults.extra_option_keys(ReqLLM.Providers.Anthropic)

    request
    |> Req.Request.register_options(extra_option_keys ++ [:anthropic_version, :anthropic_beta])
    |> Req.Request.put_header("content-type", "application/json")
    |> put_auth_headers(credential)
    |> put_subscription_headers(credential, user_opts)
    |> put_subscription_beta_param(credential, user_opts)
    |> Req.Request.put_header("anthropic-version", get_anthropic_version(user_opts))
    |> Req.Request.put_private(:req_llm_model, model)
    |> Req.Request.put_private(
      :req_llm_claude_subscription?,
      claude_subscription?(credential, user_opts)
    )
    |> put_beta_header(user_opts, credential)
    |> Req.Request.merge_options(
      ReqLLM.Provider.Defaults.finch_option(request) ++
        [model: get_api_model_id(model)] ++ user_opts
    )
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> Req.Request.prepend_request_steps(llm_encode_body: &encode_body/1)
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
    |> Req.Request.put_private(:req_llm_model, model)
  end

  defp build_request_url(opts, credential, path) do
    base_url = get_option(opts, :base_url, base_url())
    add_subscription_beta_query("#{base_url}#{path}", credential)
  end

  def attach_stream(model, context, opts, _finch_name) do
    operation = opts[:operation] || :chat
    stream_opts = Keyword.put(opts, :stream, true)

    with {:ok, resolved_model} <- ReqLLM.model(model),
         {:ok, plan} <- plan_declared_request(resolved_model, operation, context, stream_opts) do
      translated_opts =
        ReqLLM.Provider.Options.process_stream!(
          ReqLLM.Providers.Anthropic,
          operation,
          model,
          context,
          opts
        )

      default_timeout =
        if Keyword.has_key?(translated_opts, :thinking) do
          Application.get_env(:req_llm, :thinking_timeout, 300_000)
        else
          Application.get_env(:req_llm, :receive_timeout, 120_000)
        end

      translated_opts = Keyword.put_new(translated_opts, :receive_timeout, default_timeout)

      base_url =
        ReqLLM.Provider.Options.effective_base_url(
          ReqLLM.Providers.Anthropic,
          model,
          translated_opts
        )

      translated_opts = Keyword.put(translated_opts, :base_url, base_url)

      credential = resolve_credential(model, translated_opts)
      headers = build_request_headers(translated_opts, credential)
      streaming_headers = [{"Accept", "text/event-stream"} | headers]

      beta_headers =
        build_beta_headers(Keyword.put(translated_opts, :context, context), credential)

      custom_headers =
        ReqLLM.Provider.Utils.extract_custom_headers(translated_opts[:req_http_options])

      all_headers = streaming_headers ++ beta_headers ++ custom_headers

      context =
        ReqLLM.ToolCallIdCompat.apply_context(
          ReqLLM.Providers.Anthropic,
          operation,
          model,
          context,
          translated_opts
        )

      body =
        context
        |> build_request_body(get_api_model_id(model), translated_opts ++ [stream: true])
        |> shape_subscription_body({credential, translated_opts})

      url =
        build_request_url(
          translated_opts,
          {credential, translated_opts},
          request_path(plan)
        )

      encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()

      finch_request =
        :post
        |> Finch.build(url, all_headers, encoded)
        |> Finch.Request.put_private(:req_llm_request_plan, request_plan_metadata(plan))

      {:ok, finch_request}
    end
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Anthropic stream request: #{inspect(error)}"
       )}
  end

  defp plan_declared_request(%LLMDB.Model{} = model, operation, context, opts) do
    with {:ok, provider_module} <- ReqLLM.provider(model.provider) do
      input = %ReqLLM.RequestPlan.Input{
        operation: operation,
        model: model,
        input: context,
        options: opts
      }

      ReqLLM.RequestPlan.from_input(input, provider_module, :declared, operation_policy: false)
    end
  end

  defp request_plan_metadata(plan) do
    Map.take(plan, [
      :operation,
      :provider,
      :surface,
      :transport,
      :provider_module,
      :api_module,
      :warnings
    ])
  end

  defp request_path(%ReqLLM.RequestPlan{
         surface: :anthropic_messages,
         api_module: ReqLLM.Providers.Anthropic
       }),
       do: "/v1/messages"

  defp request_path(%ReqLLM.RequestPlan{model: model}) do
    raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
  end
end

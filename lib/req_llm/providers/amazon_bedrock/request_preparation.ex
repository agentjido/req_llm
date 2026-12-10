defmodule ReqLLM.Providers.AmazonBedrock.RequestPreparation do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock, only: [decode_response: 1, provider_id: 0]

  import ReqLLM.Providers.AmazonBedrock.Auth,
    only: [
      extract_aws_credentials: 3,
      extract_region: 1,
      put_aws_sigv4: 4,
      validate_aws_credentials!: 1
    ]

  import ReqLLM.Providers.AmazonBedrock.Endpoint,
    only: [base_url: 4, endpoint: 1, inference_profile_arn: 1, path_model_id: 2]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [get_embedding_formatter: 1, get_model_family: 1, with_family_formatter: 2]

  import ReqLLM.Providers.AmazonBedrock.ResponseDecoder, only: [decode_embedding_response: 1]

  import ReqLLM.Providers.AmazonBedrock.Routing,
    only: [determine_use_converse: 2, put_service_tier: 3, route: 5, route_headers: 3]

  alias ReqLLM.Error
  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameter
  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning
  alias ReqLLM.Step

  @dialyzer :no_match

  def prepare_request(:chat, model_input, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         {:ok, context} <- ReqLLM.Context.normalize(input, opts) do
      http_opts = Keyword.get(opts, :req_http_options, [])

      # Bedrock endpoints vary by streaming
      endpoint = if opts[:stream], do: "/invoke-with-response-stream", else: "/invoke"

      # Reasoning models with extended thinking need longer timeouts
      timeout =
        if ModelHelpers.reasoning_enabled?(model) do
          180_000
        else
          60_000
        end

      request =
        Req.new([url: endpoint, method: :post, receive_timeout: timeout] ++ http_opts)
        |> attach(model, Keyword.put(opts, :context, context))

      {:ok, request}
    end
  end

  def prepare_request(:object, model_input, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         {:ok, context} <- ReqLLM.Context.normalize(input, opts) do
      http_opts = Keyword.get(opts, :req_http_options, [])

      # Bedrock endpoints vary by streaming
      endpoint = if opts[:stream], do: "/invoke-with-response-stream", else: "/invoke"

      # Reasoning models with extended thinking need longer timeouts
      timeout =
        if ModelHelpers.reasoning_enabled?(model) do
          180_000
        else
          60_000
        end

      # Mark operation as :object so the formatter can handle it appropriately
      opts_with_operation = Keyword.put(opts, :operation, :object)

      request =
        Req.new([url: endpoint, method: :post, receive_timeout: timeout] ++ http_opts)
        |> attach(model, Keyword.put(opts_with_operation, :context, context))

      {:ok, request}
    end
  end

  def prepare_request(:embedding, model_input, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_input) do
      http_opts = Keyword.get(opts, :req_http_options, [])
      model_id = model.provider_model_id || model.id

      timeout =
        Keyword.get(
          opts,
          :receive_timeout,
          Application.get_env(:req_llm, :receive_timeout, 30_000)
        )

      request =
        Req.new(
          [url: "/model/#{model_id}/invoke", method: :post, receive_timeout: timeout] ++
            http_opts
        )
        |> attach_embedding(model, Keyword.put(opts, :text, text))

      {:ok, request}
    end
  end

  def prepare_request(operation, _model, _input, _opts) do
    {:error,
     InvalidParameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by Bedrock provider. Supported operations: [:chat, :object, :embedding]"
     )}
  end

  def attach(%Req.Request{} = request, model_input, user_opts) do
    %LLMDB.Model{} =
      model =
      case ReqLLM.model(model_input) do
        {:ok, m} -> m
        {:error, err} -> raise err
      end

    if model.provider != provider_id() do
      raise Error.Invalid.Provider.exception(provider: model.provider)
    end

    operation = user_opts[:operation] || :chat

    # Get AWS credentials
    {aws_creds, other_opts} = extract_aws_credentials(user_opts, model, operation)

    # Validate we have necessary AWS credentials
    validate_aws_credentials!(aws_creds)

    # Process options (validates, normalizes, and calls pre_validate_options)
    opts =
      case ReqLLM.Provider.Options.process(AmazonBedrock, operation, model, other_opts) do
        {:ok, processed_opts} -> processed_opts
        {:error, error} -> raise error
      end

    opts = put_structured_output_mode(opts, get_model_family(model.provider_model_id || model.id))

    # For Anthropic models: Remove thinking from additional_model_request_fields if it was removed by translate_options
    # This handles the case where thinking is incompatible with forced tool_choice
    opts =
      maybe_clean_thinking_after_translation(
        opts,
        get_model_family(model.provider_model_id || model.id),
        operation
      )

    region = extract_region(aws_creds)
    endpoint = endpoint(opts)
    base_url = base_url(model, user_opts, endpoint, region)

    # Use provider_model_id if set (for models requiring specific API format like inference profiles),
    # otherwise fall back to canonical model ID.
    # Note: provider_model_id is set by ReqLLM.model/1 to include inference profile prefixes
    # (e.g., "global.anthropic.claude-opus-4-6-v1") when the original model spec had one.
    model_id = model.provider_model_id || model.id

    use_converse = determine_use_converse(model_id, opts)

    {endpoint_base, formatter, model_family} =
      route(endpoint, model, use_converse, opts[:stream] == true, opts)

    operation = opts[:operation] || :chat
    compat_opts = Keyword.put(opts, :use_converse, use_converse)

    context =
      ReqLLM.ToolCallIdCompat.apply_context(
        AmazonBedrock,
        operation,
        model,
        opts[:context],
        compat_opts
      )

    opts = Keyword.put(opts, :context, context)

    updated_request =
      request
      |> Map.put(:url, URI.parse(base_url <> endpoint_base))
      |> Req.Request.register_options([
        :model,
        :context,
        :model_family,
        :use_converse,
        :operation,
        :compiled_schema,
        :tools,
        :inference_profile_arn,
        :endpoint,
        :response_formatter,
        :anthropic_structured_output_mode
      ])
      |> Req.Request.merge_options(
        ReqLLM.Provider.Defaults.finch_option(request) ++
          Enum.reject(
            [
              base_url: base_url,
              model: model_id,
              inference_profile_arn: inference_profile_arn(opts),
              endpoint: endpoint,
              model_family: model_family,
              context: opts[:context],
              use_converse: use_converse,
              operation: opts[:operation],
              compiled_schema: opts[:compiled_schema],
              tools: opts[:tools],
              response_formatter: formatter,
              anthropic_structured_output_mode: opts[:anthropic_structured_output_mode]
            ],
            fn {_key, value} -> is_nil(value) end
          )
      )

    model_body =
      model_id
      |> formatter.format_request(context, with_family_formatter(opts, model_id))
      |> put_service_tier(model_family, opts[:service_tier])

    request_with_body =
      updated_request
      |> Req.Request.put_header("content-type", "application/json")
      |> Req.Request.put_headers(route_headers(endpoint, model_family, opts))
      |> Map.put(:body, model_body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!())

    request_with_body
    |> Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> put_aws_sigv4(aws_creds, endpoint, model_family)
    # No longer attach streaming here - it's handled by attach_stream
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
  end

  def attach_embedding(%Req.Request{} = request, model_input, user_opts) do
    %LLMDB.Model{} =
      model =
      case ReqLLM.model(model_input) do
        {:ok, m} -> m
        {:error, err} -> raise err
      end

    if model.provider != provider_id() do
      raise Error.Invalid.Provider.exception(provider: model.provider)
    end

    {aws_creds, other_opts} = extract_aws_credentials(user_opts, model, :embedding)
    validate_aws_credentials!(aws_creds)

    processed_opts =
      case ReqLLM.Provider.Options.process(AmazonBedrock, :embedding, model, other_opts) do
        {:ok, opts} -> opts
        {:error, error} -> raise error
      end

    region = extract_region(aws_creds)
    base_url = base_url(model, user_opts, :runtime, region)
    model_id = model.provider_model_id || model.id
    path_id = path_model_id(model_id, processed_opts)
    {model_family, formatter} = get_embedding_formatter(model_id)

    text = processed_opts[:text]

    case formatter.format_embedding_request(model_id, text, processed_opts) do
      {:ok, model_body} ->
        updated_request =
          request
          |> Map.put(:url, URI.parse(base_url <> "/model/#{path_id}/invoke"))
          |> Req.Request.register_options([:model, :text, :operation, :model_family])
          |> Req.Request.merge_options(
            ReqLLM.Provider.Defaults.finch_option(request) ++
              [
                base_url: base_url,
                model: model_id,
                operation: :embedding,
                model_family: model_family
              ]
          )
          |> Req.Request.put_header("content-type", "application/json")
          |> Req.Request.put_private(:req_llm_model, model)
          |> Map.put(
            :body,
            model_body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()
          )

        updated_request
        |> Step.Error.attach()
        |> ReqLLM.Step.Retry.attach(user_opts)
        |> put_aws_sigv4(aws_creds, :runtime, model_family)
        |> Req.Request.append_response_steps(llm_decode_embedding: &decode_embedding_response/1)
        |> Step.Usage.attach(model)
        |> ReqLLM.Step.Telemetry.attach(model, user_opts)
        |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)

      {:error, error} ->
        raise error
    end
  end

  @doc false

  def put_structured_output_mode(opts, "anthropic"),
    do:
      Keyword.put(
        opts,
        :anthropic_structured_output_mode,
        AdapterHelpers.structured_output_mode(opts)
      )

  def put_structured_output_mode(opts, _model_family),
    do: Keyword.put(opts, :anthropic_structured_output_mode, :auto)

  # Remove thinking from additional_model_request_fields after Options.process if needed
  # This is necessary because translate_options can't modify provider_options (they get restored)
  @doc false
  def maybe_clean_thinking_after_translation(opts, model_family, operation) do
    if model_family == "anthropic" do
      # Delegate to shared PlatformReasoning module
      PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
    else
      opts
    end
  end
end

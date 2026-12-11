defmodule ReqLLM.Providers.AmazonBedrock.RequestPreparation do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]
  import ReqLLM.Providers.AmazonBedrock, only: [provider_id: 0]

  import ReqLLM.Providers.AmazonBedrock.Auth,
    only: [
      extract_aws_credentials: 3,
      extract_region: 1,
      sigv4_before_attempt: 2,
      validate_aws_credentials!: 1
    ]

  import ReqLLM.Providers.AmazonBedrock.Endpoint,
    only: [
      base_url: 4,
      endpoint: 1,
      inference_profile_arn: 1,
      path_model_id: 2,
      stream_accept: 1
    ]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [get_embedding_formatter: 1, get_model_family: 1, with_family_formatter: 2]

  import ReqLLM.Providers.AmazonBedrock.Routing,
    only: [determine_use_converse: 2, put_service_tier: 3, route: 5, route_headers: 3]

  alias ReqLLM.Error
  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameter
  alias ReqLLM.HTTP.Request
  alias ReqLLM.ModelHelpers
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  @dialyzer :no_match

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
  def prepare_request(:chat, model_input, input, opts) do
    prepare_generation_request(:chat, model_input, input, opts)
  end

  def prepare_request(:object, model_input, input, opts) do
    prepare_generation_request(
      :object,
      model_input,
      input,
      Keyword.put(opts, :operation, :object)
    )
  end

  def prepare_request(:embedding, model_input, text, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         :ok <- validate_provider_model(model) do
      {aws_creds, other_opts} = extract_aws_credentials(opts, model, :embedding)
      validate_aws_credentials!(aws_creds)
      ensure_sigv4_if_iam!(aws_creds)

      opts_with_text = Keyword.put(other_opts, :text, text)

      with {:ok, processed_opts} <-
             Options.process(AmazonBedrock, :embedding, model, opts_with_text) do
        region = extract_region(aws_creds)
        resolved_base_url = base_url(model, opts, :runtime, region)
        model_id = model.provider_model_id || model.id
        path_id = path_model_id(model_id, processed_opts)
        {model_family, formatter} = get_embedding_formatter(model_id)

        case formatter.format_embedding_request(
               model_id,
               processed_opts[:text],
               processed_opts
             ) do
          {:ok, model_body} ->
            ordered_body = ReqLLM.Schema.apply_property_ordering(model_body)
            encoded_body = Jason.encode!(ordered_body)
            http_options = extract_http_options(processed_opts)
            default_timeout = Application.get_env(:req_llm, :receive_timeout, 30_000)

            headers =
              [{"content-type", "application/json"}] ++ extract_custom_headers(http_options)

            before_attempt =
              [
                sigv4_before_attempt(aws_creds,
                  endpoint: :runtime,
                  region: region,
                  model_family: model_family
                )
              ] ++ List.wrap(Map.get(http_options, :before_attempt))

            request_options =
              build_transport_options(processed_opts, http_options, default_timeout)

            private = %{
              model: model,
              req_llm_model: model,
              model_id: model_id,
              operation: :embedding,
              text: text,
              model_family: model_family,
              options: processed_opts,
              provider_mod: AmazonBedrock,
              telemetry_original_opts: Keyword.get(processed_opts, :telemetry_original_opts),
              req_llm_pricing_context: Keyword.get(processed_opts, :pricing_context),
              fixture: Keyword.get(processed_opts, :fixture)
            }

            {:ok,
             Request.new(
               method: :post,
               url: resolved_base_url <> "/model/#{path_id}/invoke",
               headers: headers,
               body: encoded_body,
               before_attempt: before_attempt,
               on_finch_request:
                 Keyword.get(processed_opts, :on_finch_request) ||
                   Map.get(http_options, :on_finch_request),
               post_decode: Map.get(http_options, :post_decode),
               options: request_options,
               private: private
             )}

          {:error, error} ->
            {:error, error}
        end
      end
    end
  end

  def prepare_request(operation, _model, _input, _opts) do
    {:error,
     InvalidParameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by Bedrock provider. Supported operations: [:chat, :object, :embedding]"
     )}
  end

  defp prepare_generation_request(operation, model_input, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_input),
         :ok <- validate_provider_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(input, opts) do
      stream? = Keyword.get(opts, :stream, false) == true
      {aws_creds, other_opts} = extract_aws_credentials(opts, model, operation)
      validate_aws_credentials!(aws_creds)
      ensure_sigv4_if_iam!(aws_creds)

      opts_to_process = prepare_process_opts(other_opts, context, operation, stream?)

      with {:ok, processed_opts} <-
             Options.process(AmazonBedrock, operation, model, opts_to_process) do
        model_id = model.provider_model_id || model.id
        model_family_base = get_model_family(model_id)

        processed_opts =
          processed_opts
          |> put_structured_output_mode(model_family_base)
          |> maybe_clean_thinking_after_translation(model_family_base, operation)

        region = extract_region(aws_creds)
        resolved_endpoint = endpoint(processed_opts)
        resolved_base_url = base_url(model, opts, resolved_endpoint, region)
        use_converse = determine_use_converse(model_id, processed_opts)

        {endpoint_path, formatter, model_family} =
          route(resolved_endpoint, model, use_converse, stream?, processed_opts)

        compat_opts = Keyword.put(processed_opts, :use_converse, use_converse)

        context =
          ReqLLM.ToolCallIdCompat.apply_context(
            AmazonBedrock,
            operation,
            model,
            context,
            compat_opts
          )

        processed_opts = Keyword.put(processed_opts, :context, context)

        model_body =
          model_id
          |> formatter.format_request(context, with_family_formatter(processed_opts, model_id))
          |> put_service_tier(model_family, processed_opts[:service_tier])

        encoded_body =
          model_body
          |> ReqLLM.Schema.apply_property_ordering()
          |> Jason.encode!()

        http_options = extract_http_options(processed_opts)

        headers =
          [{"content-type", "application/json"}]
          |> maybe_append_stream_accept(stream?, processed_opts)
          |> Kernel.++(route_headers(resolved_endpoint, model_family, processed_opts))
          |> Kernel.++(extract_custom_headers(http_options))

        before_attempt =
          [
            sigv4_before_attempt(aws_creds,
              endpoint: resolved_endpoint,
              region: region,
              model_family: model_family
            )
          ] ++ List.wrap(Map.get(http_options, :before_attempt))

        default_timeout =
          if ModelHelpers.reasoning_enabled?(model) do
            180_000
          else
            60_000
          end

        request_options = build_transport_options(processed_opts, http_options, default_timeout)

        private = %{
          model: model,
          req_llm_model: model,
          model_id: model_id,
          operation: operation,
          context: context,
          model_family: model_family,
          use_converse: use_converse,
          endpoint: resolved_endpoint,
          response_formatter: formatter,
          formatter: formatter,
          inference_profile_arn: inference_profile_arn(processed_opts),
          compiled_schema: processed_opts[:compiled_schema],
          tools: processed_opts[:tools],
          anthropic_structured_output_mode: processed_opts[:anthropic_structured_output_mode],
          stream: stream?,
          options: processed_opts,
          provider_mod: AmazonBedrock,
          telemetry_original_opts: Keyword.get(processed_opts, :telemetry_original_opts),
          req_llm_pricing_context: Keyword.get(processed_opts, :pricing_context),
          fixture: Keyword.get(processed_opts, :fixture)
        }

        {:ok,
         Request.new(
           method: :post,
           url: resolved_base_url <> endpoint_path,
           headers: headers,
           body: encoded_body,
           before_attempt: before_attempt,
           on_finch_request:
             Keyword.get(processed_opts, :on_finch_request) ||
               Map.get(http_options, :on_finch_request),
           post_decode: Map.get(http_options, :post_decode),
           options: request_options,
           private: private
         )}
      end
    end
  end

  defp prepare_process_opts(opts, context, operation, true) do
    opts
    |> Options.strip_stream_request_options()
    |> Keyword.delete(:finch_name)
    |> Keyword.merge(stream: true, context: context, operation: operation)
  end

  defp prepare_process_opts(opts, context, operation, false) do
    opts
    |> Keyword.put(:context, context)
    |> Keyword.put(:operation, operation)
  end

  defp validate_provider_model(%LLMDB.Model{provider: provider}) do
    if provider == provider_id() do
      :ok
    else
      {:error, Error.Invalid.Provider.exception(provider: provider)}
    end
  end

  defp ensure_sigv4_if_iam!(aws_creds) do
    if AWSAuthAdapter.credentials?(aws_creds) do
      AWSAuthAdapter.ensure_available!()
    end

    :ok
  end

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

  defp maybe_append_stream_accept(headers, false, _opts), do: headers

  defp maybe_append_stream_accept(headers, true, opts) do
    headers ++ [{"accept", stream_accept(opts)}]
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

  @doc false
  def maybe_clean_thinking_after_translation(opts, model_family, operation) do
    if model_family == "anthropic" do
      PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
    else
      opts
    end
  end
end

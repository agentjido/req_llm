defmodule ReqLLM.Providers.AmazonBedrock.RequestPreparation do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock.Auth,
    only: [
      extract_aws_credentials: 3,
      extract_aws_credentials: 4,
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

  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameter
  alias ReqLLM.HTTP.Request
  alias ReqLLM.ModelHelpers
  alias ReqLLM.Provider.HTTPRequest, as: ProviderRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  @dialyzer :no_match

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
         :ok <- ProviderRequest.validate_provider(AmazonBedrock, model) do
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

            private =
              ProviderRequest.base_private(AmazonBedrock, model, :embedding, processed_opts, %{
                model_id: model_id,
                text: text,
                model_family: model_family
              })

            {:ok,
             ProviderRequest.build(
               opts: processed_opts,
               url: resolved_base_url <> "/model/#{path_id}/invoke",
               headers: [{"content-type", "application/json"}],
               body: encoded_body,
               before_attempt: [
                 sigv4_before_attempt(aws_creds,
                   endpoint: :runtime,
                   region: region,
                   model_family: model_family
                 )
               ],
               default_timeout: Application.get_env(:req_llm, :receive_timeout, 30_000),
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

  @doc false
  def prepare_planned_request(plan, input) do
    opts = Keyword.put(plan.options, :operation, plan.operation)
    prepare_generation_request(plan.operation, plan.model, input, opts, plan)
  end

  defp prepare_generation_request(operation, model_input, input, opts, plan \\ nil) do
    with {:ok, model} <- ReqLLM.model(model_input),
         :ok <- ProviderRequest.validate_provider(AmazonBedrock, model),
         {:ok, context} <- ReqLLM.Context.normalize(input, opts) do
      stream? = Keyword.get(opts, :stream, false) == true
      {aws_creds, other_opts} = extract_aws_credentials(opts, model, operation, plan)
      validate_aws_credentials!(aws_creds)
      ensure_sigv4_if_iam!(aws_creds)

      opts_to_process = prepare_process_opts(other_opts, context, operation, stream?)

      with {:ok, processed_opts} <-
             Options.process(AmazonBedrock, operation, model, opts_to_process, plan) do
        model_id = model.provider_model_id || model.id
        model_family_base = get_model_family(model_id)

        processed_opts =
          processed_opts
          |> put_structured_output_mode(model_family_base)
          |> maybe_clean_thinking_after_translation(model_family_base, operation)

        region = extract_region(aws_creds)
        resolved_endpoint = endpoint(processed_opts)
        resolved_base_url = base_url(model, opts, resolved_endpoint, region)

        {endpoint_path, formatter, model_family} =
          (plan && plan.provider_route) ||
            route(
              resolved_endpoint,
              model,
              determine_use_converse(model_id, processed_opts),
              stream?,
              processed_opts
            )

        use_converse = model_family == :converse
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

        headers =
          [{"content-type", "application/json"}]
          |> maybe_append_stream_accept(stream?, processed_opts)
          |> Kernel.++(route_headers(resolved_endpoint, model_family, processed_opts))

        before_attempt =
          [
            sigv4_before_attempt(aws_creds,
              endpoint: resolved_endpoint,
              region: region,
              model_family: model_family
            )
          ]

        private =
          ProviderRequest.base_private(AmazonBedrock, model, operation, processed_opts, %{
            model_id: model_id,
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
            stream: stream?
          })

        {:ok,
         ProviderRequest.build(
           opts: processed_opts,
           url: resolved_base_url <> endpoint_path,
           headers: headers,
           body: encoded_body,
           before_attempt: before_attempt,
           default_timeout: if(ModelHelpers.reasoning_enabled?(model), do: 180_000, else: 60_000),
           private: private
         )}
      end
    end
  end

  defp prepare_process_opts(opts, context, operation, true) do
    opts
    |> ProviderRequest.strip_stream_request_options()
    |> Keyword.merge(stream: true, context: context, operation: operation)
  end

  defp prepare_process_opts(opts, context, operation, false) do
    opts
    |> Keyword.put(:context, context)
    |> Keyword.put(:operation, operation)
  end

  defp ensure_sigv4_if_iam!(aws_creds) do
    if AWSAuthAdapter.credentials?(aws_creds) do
      AWSAuthAdapter.ensure_available!()
    end

    :ok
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

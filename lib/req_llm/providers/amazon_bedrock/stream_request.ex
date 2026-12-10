defmodule ReqLLM.Providers.AmazonBedrock.StreamRequest do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock.Auth,
    only: [extract_aws_credentials: 3, sign_aws_request: 5, validate_aws_credentials!: 1]

  import ReqLLM.Providers.AmazonBedrock.Endpoint,
    only: [base_url: 4, endpoint: 1, stream_accept: 1]

  import ReqLLM.Providers.AmazonBedrock.ModelFamily,
    only: [get_model_family: 1, with_family_formatter: 2]

  import ReqLLM.Providers.AmazonBedrock.RequestPreparation,
    only: [maybe_clean_thinking_after_translation: 3, put_structured_output_mode: 2]

  import ReqLLM.Providers.AmazonBedrock.Routing,
    only: [determine_use_converse: 2, put_service_tier: 3, route: 5, route_headers: 3]

  alias ReqLLM.Providers.AmazonBedrock

  @dialyzer :no_match

  def attach_stream(model, context, opts, _finch_name) do
    operation = opts[:operation] || :chat

    # Get AWS credentials
    {aws_creds, other_opts} = extract_aws_credentials(opts, model, operation)

    # Validate we have necessary AWS credentials
    validate_aws_credentials!(aws_creds)

    translated_opts =
      ReqLLM.Provider.Options.process_stream!(
        AmazonBedrock,
        operation,
        model,
        context,
        other_opts
      )

    # Get model ID - use provider_model_id if set (for models requiring specific API format),
    # otherwise fall back to canonical model ID
    model_id = model.provider_model_id || model.id
    endpoint = endpoint(translated_opts)

    use_converse = determine_use_converse(model_id, translated_opts)

    {path, formatter, model_family} =
      route(endpoint, model, use_converse, true, translated_opts)

    translated_opts =
      translated_opts
      |> Keyword.put(:use_converse, use_converse)
      |> put_structured_output_mode(get_model_family(model_id))
      |> maybe_clean_thinking_after_translation(get_model_family(model_id), operation)

    context =
      ReqLLM.ToolCallIdCompat.apply_context(
        AmazonBedrock,
        operation,
        model,
        context,
        translated_opts
      )

    # Build request body with translated options
    body =
      model_id
      |> formatter.format_request(context, with_family_formatter(translated_opts, model_id))
      |> put_service_tier(model_family, translated_opts[:service_tier])

    json_body = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()

    # Ensure json_body is binary
    if !is_binary(json_body) do
      raise ArgumentError, "JSON body must be binary, got: #{inspect(json_body)}"
    end

    # Construct streaming URL
    region = aws_creds.region || "us-east-1"
    base_url = base_url(model, opts, endpoint, region)
    host = URI.parse(base_url).authority
    url = base_url <> path

    # Create base headers for AWS signature
    headers =
      [
        {"Content-Type", "application/json"},
        {"Accept", stream_accept(translated_opts)},
        {"Host", host}
      ] ++ route_headers(endpoint, model_family, translated_opts)

    # Build Finch request (without signature yet)
    finch_request = Finch.build(:post, url, headers, json_body)

    # Add AWS Signature V4
    signed_request = sign_aws_request(finch_request, aws_creds, base_url, endpoint, model_family)

    {:ok, signed_request}
  rescue
    error ->
      require Logger

      Logger.error(
        "Error in attach_stream: #{Exception.message(error)}\nStacktrace: #{Exception.format_stacktrace(__STACKTRACE__)}"
      )

      {:error, {:bedrock_stream_build_failed, error}}
  end
end

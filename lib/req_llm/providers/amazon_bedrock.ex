defmodule ReqLLM.Providers.AmazonBedrock do
  @moduledoc """
  AWS Bedrock provider implementation using the Provider behavior.

  Supports AWS Bedrock's unified API for accessing multiple AI models including:
  - Anthropic Claude models (fully implemented)
  - Meta Llama models (fully implemented)
  - Mistral AI models (fully implemented)
  - Amazon Nova models (extensible)
  - Cohere models (extensible)
  - And more as AWS adds them

  ## Authentication

  Bedrock supports two authentication methods:

  ### API Keys (Simplest - Introduced July 2025)

  AWS Bedrock API keys provide simplified authentication with Bearer tokens:

      # Option 1: Environment variable (recommended)
      export AWS_BEARER_TOKEN_BEDROCK=your-api-key
      export AWS_REGION=us-east-1

      # Option 2: Pass directly in options
      ReqLLM.generate_text(
        "amazon_bedrock:anthropic.claude-3-sonnet-20240229-v1:0",
        "Hello",
        api_key: "your-api-key",
        region: "us-east-1"
      )

  **Note**: API keys cannot be used with InvokeModelWithBidirectionalStream, Agents, or Data Automation operations.
  Short-term keys (up to 12 hours) are recommended for production. Long-term keys are for exploration only.

  ### IAM Credentials (AWS Signature V4)

  Traditional AWS authentication using access keys:

      # Option 1: Environment variables
      export AWS_ACCESS_KEY_ID=AKIA...
      export AWS_SECRET_ACCESS_KEY=...
      export AWS_REGION=us-east-1

      # Option 2: Pass directly in options
      ReqLLM.generate_text(
        "amazon_bedrock:anthropic.claude-3-sonnet-20240229-v1:0",
        "Hello",
        access_key_id: "AKIA...",
        secret_access_key: "...",
        region: "us-east-1"
      )

      # Option 3: Use ReqLLM.Keys (with composite key)
      ReqLLM.put_key(:aws_bedrock, %{
        access_key_id: "AKIA...",
        secret_access_key: "...",
        region: "us-east-1"
      })

  ## Known Limitations

  ### AWS Signature V4 Expiry with Long-Running Requests

  AWS Signature V4 (used for all AWS API requests) has a hardcoded 5-minute expiry time.
  This creates a fundamental limitation for requests that take longer than 5 minutes to complete:

  - AWS validates the signature when **responding**, not when receiving the request
  - If a request takes >5 minutes to complete, AWS will reject it with a 403 "Signature expired" error
  - This affects slow models with large outputs (e.g., Claude Opus 4/4.1 with max token limits)
  - The 5-minute limit cannot be extended or configured - it's part of the AWS SigV4 spec
  - No workaround exists without implementing request re-signing during long-running requests

  From [AWS IAM documentation](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_aws-signing.html):
  > In most cases, a request must reach AWS within five minutes of the time stamp in the request.

  **Impact:** Tests or production code using slow models with high token limits may intermittently
  fail with signature expiry errors. Consider using shorter timeouts or faster model variants for
  time-critical applications.

  ## Examples

      # Simple text generation with Claude on Bedrock
      model = ReqLLM.model("amazon_bedrock:anthropic.claude-3-sonnet-20240229-v1:0")
      {:ok, response} = ReqLLM.generate_text(model, "Hello!")

      # Streaming
      {:ok, response} = ReqLLM.stream_text(model, "Tell me a story")
      response
      |> ReqLLM.StreamResponse.tokens()
      |> Stream.each(&IO.write/1)
      |> Stream.run()

      # Tool calling (for models that support it)
      tools = [%ReqLLM.Tool{name: "get_weather", ...}]
      {:ok, response} = ReqLLM.generate_text(model, "What's the weather?", tools: tools)

  ## Extending for New Models

  To add support for a new model family:

  1. Add the model family to `@model_families`
  2. Implement format functions in the corresponding module (e.g., `ReqLLM.Providers.Bedrock.Meta`)
  3. The functions needed are:
     - `format_request/3` - Convert ReqLLM context to provider format
     - `parse_response/2` - Convert provider response to ReqLLM format
     - `parse_stream_chunk/2` - Handle streaming responses
  """

  use ReqLLM.Provider,
    id: :amazon_bedrock,
    default_base_url: "https://bedrock-runtime.{region}.amazonaws.com",
    default_env_key: "AWS_ACCESS_KEY_ID"

  import ReqLLM.Provider.Utils,
    only: [ensure_parsed_body: 1]

  alias ReqLLM.Error
  alias ReqLLM.Error.Invalid.Parameter, as: InvalidParameter
  alias ReqLLM.ModelHelpers
  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter
  alias ReqLLM.Providers.AmazonBedrock.AWSEventStream
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Anthropic.PlatformReasoning
  alias ReqLLM.Step

  @impl ReqLLM.Provider
  def batch_adapter, do: ReqLLM.Providers.AmazonBedrock.Batch

  @provider_schema [
    api_key: [
      type: :string,
      doc:
        "Bedrock API key for simplified authentication (can also use AWS_BEARER_TOKEN_BEDROCK env var). Alternative to IAM credentials."
    ],
    region: [
      type: :string,
      default: "us-east-1",
      doc: "AWS region where Bedrock is available"
    ],
    access_key_id: [
      type: :string,
      doc: "AWS Access Key ID (can also use AWS_ACCESS_KEY_ID env var)"
    ],
    secret_access_key: [
      type: :string,
      doc: "AWS Secret Access Key (can also use AWS_SECRET_ACCESS_KEY env var)"
    ],
    session_token: [
      type: :string,
      doc: "AWS Session Token for temporary credentials"
    ],
    inference_profile_arn: [
      type: :string,
      doc: "Application inference profile to call the model through on the native Runtime APIs"
    ],
    endpoint: [
      type: {:in, [:runtime, :mantle]},
      default: :runtime,
      doc:
        "Bedrock endpoint the request goes to: bedrock-runtime (InvokeModel/Converse), or bedrock-mantle (Responses for response-shaped models, Chat Completions for other compatible models, Messages for Claude)"
    ],
    runtime_api: [
      type: {:in, [:native, :compatible]},
      default: :native,
      doc:
        "API used on bedrock-runtime: `:native` (InvokeModel/Converse) or `:compatible` (the bedrock-mantle routes: Responses, Chat Completions, Messages for Claude). Ignored on bedrock-mantle"
    ],
    project: [
      type: :string,
      doc:
        "[Project](https://docs.aws.amazon.com/bedrock/latest/userguide/projects.html) the request is attributed to. Ignored by InvokeModel and Converse"
    ],
    mantle_base_path: [
      type: {:in, ["/v1", "/openai/v1"]},
      doc:
        "Base path of the OpenAI-compatible routes on bedrock-mantle. Default: `/openai/v1` for OpenAI GPT (not gpt-oss), Gemma 4 and Grok models, `/v1` for every other family. Ignored for Claude and on bedrock-runtime"
    ],
    store: [
      type: :boolean,
      default: false,
      doc:
        "Store Responses input and output for later use. Defaults to false. Ignored on other routes"
    ],
    use_converse: [
      type: :boolean,
      doc: "Force use of Bedrock Converse API (default: auto-detect based on tools presence)"
    ],
    tool_search: [
      type: :map,
      doc: """
      Claude only. Enable Anthropic's server-side tool search so tools marked
      `provider_options: [anthropic: [defer_loading: true]]` load on demand:
      - `variant` - `:bm25` (natural-language queries, default) or `:regex`

      Tool search is served by InvokeModel only, so the request stays on the
      native API (Converse is not auto-selected).
      """
    ],
    additional_model_request_fields: [
      type: :map,
      doc:
        "Additional model-specific request fields (e.g., thinking config for Claude extended thinking)"
    ],
    guardrail_identifier: [
      type: :string,
      doc: "Bedrock Guardrail id or ARN applied to the request (bedrock-runtime only)"
    ],
    guardrail_version: [
      type: :string,
      doc:
        "Guardrail version (\"DRAFT\" or a published number). Required with guardrail_identifier"
    ],
    guardrail_trace: [
      type: {:in, ["enabled", "disabled", "enabled_full"]},
      doc: "Guardrail trace detail returned in the response"
    ],
    prompt_cache: [
      type: :boolean,
      doc:
        "Enable automatic prompt cache checkpoints after tools, system, and the `cache_messages` position"
    ],
    prompt_cache_ttl: [
      type: {:in, ["5m", "1h"]},
      doc: "TTL for automatic checkpoints. Omitted when unset"
    ],
    cache_messages: [
      type: {:or, [:boolean, :integer]},
      doc: """
      Add a checkpoint at a message position (requires prompt_cache: true).
      - `-1` or `true` - last message
      - `-2` - second-to-last, `-3` - third-to-last, etc.
      - `0` - first message, `1` - second, etc.
      """
    ],
    anthropic_prompt_cache: [
      type: :boolean,
      doc: "Alias of prompt_cache"
    ],
    anthropic_prompt_cache_ttl: [
      type: :string,
      doc: "Alias of prompt_cache_ttl"
    ],
    anthropic_cache_messages: [
      type: {:or, [:boolean, :integer]},
      doc: "Alias of cache_messages"
    ],
    anthropic_beta: [
      type: {:list, :string},
      doc:
        "Beta feature flags for Anthropic models on Bedrock (e.g., [\"context-1m-2025-08-07\"])"
    ],
    anthropic_structured_output_mode: [
      type: {:in, [:auto, :json_schema]},
      default: :auto,
      doc: """
      Structured output strategy for Claude `:object` generation:
      - `:auto` (default) - best-effort tool calling
      - `:json_schema` - grammar-constrained decoding via `outputConfig.textFormat` on Converse
        and `output_config.format` on InvokeModel and the bedrock-mantle Messages API

      `:json_schema` fails before the request is sent on Converse with cited documents, which
      Bedrock does not combine with structured output. Defined tools stay callable, so the
      model can answer with a tool call and no object.
      """
    ],
    service_tier: [
      type: :string,
      default: "default",
      doc:
        "[Service tier](https://docs.aws.amazon.com/bedrock/latest/userguide/service-tiers-inference.html) the request runs on. Omitted when \"default\""
    ],
    input_type: [
      type: {:in, ["search_document", "search_query", "classification", "clustering"]},
      default: "search_document",
      doc: "Input type for Cohere embedding models"
    ],
    embedding_types: [
      type: {:list, {:in, ["float", "int8", "uint8", "binary", "ubinary"]}},
      default: ["float"],
      doc: "Output formats for Cohere embeddings"
    ],
    truncate: [
      type: {:in, ["NONE", "LEFT", "RIGHT"]},
      default: "NONE",
      doc: "Truncation strategy for Cohere embedding models"
    ],
    images: [
      type: {:list, :string},
      doc: "List of base64-encoded images for Cohere image embeddings"
    ],
    inputs: [
      type: {:list, :map},
      doc: "List of mixed content parts for Cohere interleaved embeddings"
    ]
  ]

  @dialyzer :no_match
  # Base URL will be constructed with region
  @model_families %{
    "anthropic" => ReqLLM.Providers.AmazonBedrock.Anthropic,
    "openai" => ReqLLM.Providers.AmazonBedrock.OpenAI,
    "meta" => ReqLLM.Providers.AmazonBedrock.Meta
  }

  @embedding_families %{
    "cohere" => ReqLLM.Providers.AmazonBedrock.Cohere
  }

  def default_base_url do
    # Override to handle region template
    "https://bedrock-runtime.{region}.amazonaws.com"
  end

  @impl ReqLLM.Provider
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

  @impl ReqLLM.Provider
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

  @impl ReqLLM.Provider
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

  @impl ReqLLM.Provider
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
      case ReqLLM.Provider.Options.process(__MODULE__, operation, model, other_opts) do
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
        __MODULE__,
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
      case ReqLLM.Provider.Options.process(__MODULE__, :embedding, model, other_opts) do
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

  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, _finch_name) do
    operation = opts[:operation] || :chat

    # Get AWS credentials
    {aws_creds, other_opts} = extract_aws_credentials(opts, model, operation)

    # Validate we have necessary AWS credentials
    validate_aws_credentials!(aws_creds)

    translated_opts =
      ReqLLM.Provider.Options.process_stream!(
        __MODULE__,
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
        __MODULE__,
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

  @impl ReqLLM.Provider
  def stream_protocol_parser(_model, opts) do
    if compatible_api?(opts),
      do: &ReqLLM.Provider.parse_stream_protocol/2,
      else: &parse_stream_protocol/2
  end

  @impl ReqLLM.Provider
  def parse_stream_protocol(chunk, buffer) do
    data = (buffer || "") <> chunk

    case AWSEventStream.parse_binary(data) do
      {:ok, events, rest} ->
        {:ok, events, rest}

      {:incomplete, incomplete_data} ->
        {:incomplete, incomplete_data}

      {:error, reason} ->
        require Logger

        Logger.error("Bedrock parse error: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl ReqLLM.Provider
  def decode_stream_event(%{exception: type, payload: payload}, _model) do
    [stream_exception_chunk(type, payload)]
  end

  def decode_stream_event(%{data: _} = event, model) do
    {chunks, _state} = decode_stream_event(event, model, init_stream_state(model))
    chunks
  end

  def decode_stream_event(event, model) when is_map(event) do
    model_id = model.provider_model_id || model.id

    formatter =
      if converse_event?(event) do
        ReqLLM.Providers.AmazonBedrock.Converse
      else
        model_family = get_model_family(model_id)
        get_formatter_module(model_family)
      end

    decode_formatter_stream_event(formatter, event) ++ guardrail_stream_chunks(event)
  end

  def decode_stream_event(_data, _model) do
    []
  end

  @impl ReqLLM.Provider
  def init_stream_state(model) do
    model_id = model.provider_model_id || model.id

    case get_model_family(model_id) do
      "anthropic" -> ReqLLM.Providers.Anthropic.Response.init_stream_state()
      _ -> nil
    end
  end

  @impl ReqLLM.Provider
  def decode_stream_event(%{exception: type, payload: payload}, _model, state) do
    {[stream_exception_chunk(type, payload)], state}
  end

  def decode_stream_event(%{data: %{"choices" => _}} = event, model, state) do
    model_id = model.provider_model_id || model.id
    openai = %{model | id: model_id, provider: :openai}
    {ReqLLM.Provider.Defaults.default_decode_stream_event(event, openai), state}
  end

  def decode_stream_event(%{data: _} = event, model, state) do
    model_id = model.provider_model_id || model.id

    case mantle_wire(model) do
      :messages ->
        ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model, state)

      :responses ->
        ReqLLM.Providers.AmazonBedrock.Responses.decode_stream_event(event, model, state)

      :chat_completions ->
        openai = %{model | id: model_id, provider: :openai}
        {ReqLLM.Provider.Defaults.default_decode_stream_event(event, openai), state}
    end
  end

  def decode_stream_event(event, model, state) when is_map(event) do
    model_id = model.provider_model_id || model.id

    {chunks, state} =
      cond do
        converse_event?(event) ->
          state = state || init_stream_state(model) || %{}

          {chunks, converse_state} =
            ReqLLM.Providers.AmazonBedrock.Converse.decode_stream_event(event, state[:converse])

          {chunks, Map.put(state, :converse, converse_state)}

        get_model_family(model_id) == "anthropic" ->
          ReqLLM.Providers.Anthropic.Response.decode_stream_event(%{data: event}, model, state)

        true ->
          formatter = get_formatter_module(get_model_family(model_id))
          {decode_formatter_stream_event(formatter, event), state}
      end

    {chunks ++ guardrail_stream_chunks(event), state}
  end

  def decode_stream_event(_event, _model, state) do
    {[], state}
  end

  defp guardrail_stream_chunks(%{"amazon-bedrock-guardrailAction" => action} = event) do
    meta = %{
      provider_meta: Map.take(event, ["amazon-bedrock-guardrailAction", "amazon-bedrock-trace"])
    }

    meta =
      if action == "INTERVENED", do: Map.put(meta, :finish_reason, :content_filter), else: meta

    [ReqLLM.StreamChunk.meta(meta)]
  end

  defp guardrail_stream_chunks(_event), do: []

  defp stream_exception_chunk(type, payload) do
    error =
      ReqLLM.Error.API.Request.exception(
        reason: payload["message"],
        response_body: payload,
        provider_code: type
      )

    ReqLLM.StreamChunk.meta(%{finish_reason: :error, error: error, terminal?: true})
  end

  @impl ReqLLM.Provider
  def flush_stream_state(model, state) do
    model_id = model.provider_model_id || model.id

    {chunks, state} =
      case get_model_family(model_id) do
        "anthropic" -> ReqLLM.Providers.Anthropic.Response.flush_stream_state(model, state)
        _ -> {[], state}
      end

    case state do
      %{converse: converse_state} ->
        {converse_chunks, converse_state} =
          ReqLLM.Providers.AmazonBedrock.Converse.flush_stream_state(converse_state)

        {chunks ++ converse_chunks, Map.put(state, :converse, converse_state)}

      _ ->
        {chunks, state}
    end
  end

  # Note: pre_validate_options is not yet a formal Provider callback
  # It's called by Options.process/4 if the provider exports it
  def pre_validate_options(operation, model, opts) do
    if operation in [:chat, :object] and endpoint(opts) == :runtime and compatible_api?(opts) and
         inference_profile_arn(opts) do
      raise InvalidParameter.exception(
              parameter: "inference_profile_arn requires runtime_api: :native on bedrock-runtime"
            )
    end

    if ModelHelpers.adaptive_thinking_required?(model) do
      PlatformReasoning.prepare_adaptive_options(operation, model, opts)
    else
      {maybe_translate_reasoning_params(model, opts), []}
    end
  end

  # Translate reasoning_effort/reasoning_token_budget to Bedrock additionalModelRequestFields
  # Only for Claude models that support extended thinking
  defp maybe_translate_reasoning_params(model, opts) do
    model_id = model.provider_model_id || model.id

    is_claude = String.contains?(model_id, "anthropic.claude")

    has_reasoning =
      ModelHelpers.reasoning_enabled?(model) or ModelHelpers.adaptive_thinking_required?(model)

    if is_claude and has_reasoning do
      {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)
      {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)

      cond do
        reasoning_budget && is_integer(reasoning_budget) ->
          PlatformReasoning.add_reasoning_to_additional_fields(opts, reasoning_budget, model)

        reasoning_effort && reasoning_effort != :none ->
          budget = Anthropic.map_reasoning_effort_to_budget(reasoning_effort)

          opts
          |> PlatformReasoning.add_reasoning_to_additional_fields(budget, model)
          |> PlatformReasoning.maybe_add_effort_to_additional_fields(reasoning_effort, model)

        true ->
          opts
      end
    else
      opts
    end
  end

  # Detect whether a streaming event is from the Converse API (camelCase keys)
  # vs InvokeModel/native API (which uses "type" field with snake_case values).
  @converse_event_keys ~w(contentBlockDelta contentBlockStart contentBlockStop messageStart messageStop metadata)
  defp converse_event?(event) when is_map(event) do
    Enum.any?(@converse_event_keys, &Map.has_key?(event, &1))
  end

  # Formatters may return a single chunk or a list — one wire event can decode
  # to content plus trailing metadata (annotations, reasoning details, logprobs).
  defp decode_formatter_stream_event(formatter, event) do
    case formatter.parse_stream_chunk(event, %{}) do
      {:ok, nil} -> []
      {:ok, chunks} when is_list(chunks) -> chunks
      {:ok, chunk} -> [chunk]
      {:error, _} -> []
    end
  end

  @impl ReqLLM.Provider
  def extract_usage(body, model) when is_map(body) do
    # Delegate to model family formatter
    model_family = get_model_family(model.provider_model_id || model.id)
    formatter = get_formatter_module(model_family)

    if function_exported?(formatter, :extract_usage, 2) do
      call_formatter(formatter, :extract_usage, [body, model])
    else
      {:error, :no_usage_extractor}
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  def wrap_response(%ReqLLM.Providers.AmazonBedrock.Response{} = already_wrapped) do
    # Don't double-wrap
    already_wrapped
  end

  def wrap_response(data) when is_map(data) do
    %ReqLLM.Providers.AmazonBedrock.Response{payload: data}
  end

  def wrap_response(data), do: data

  @aws_credential_keys [:api_key, :access_key_id, :secret_access_key, :session_token, :region]

  defp extract_aws_credentials(opts, model, operation) do
    passed_creds =
      opts |> normalize_provider_options!(model, operation) |> passed_aws_credentials()

    other_opts = Keyword.drop(opts, @aws_credential_keys)

    creds =
      cond do
        passed_creds[:api_key] ->
          %{
            api_key: passed_creds[:api_key],
            region: passed_creds[:region] || System.get_env("AWS_REGION") || "us-east-1"
          }

        passed_creds[:access_key_id] && passed_creds[:secret_access_key] ->
          AWSAuthAdapter.from_map(passed_creds)

        env_api_key = System.get_env("AWS_BEARER_TOKEN_BEDROCK") ->
          %{
            api_key: env_api_key,
            region: passed_creds[:region] || System.get_env("AWS_REGION") || "us-east-1"
          }

        true ->
          with_region(AWSAuthAdapter.from_env(), passed_creds[:region])
      end

    {creds, other_opts}
  end

  defp normalize_provider_options!(opts, model, operation) do
    with {:ok, namespaced, _warnings} <-
           ReqLLM.Provider.Options.Namespace.normalize(__MODULE__, operation, model, opts),
         {:ok, normalized} <-
           ReqLLM.Provider.Options.normalize_flat_provider_options(__MODULE__, namespaced) do
      normalized
    else
      {:error, error} -> raise error
    end
  end

  defp passed_aws_credentials(opts) do
    Enum.flat_map(@aws_credential_keys, fn key ->
      case opts[key] || get_in(opts, [:provider_options, key]) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  defp with_region(nil, _region), do: nil
  defp with_region(creds, nil), do: creds
  defp with_region(creds, region), do: %{creds | region: region}

  defp validate_aws_credentials!(nil) do
    raise ArgumentError, """
    AWS credentials required for Bedrock. Please provide either:

    1. API Key (simplest):
       AWS_BEARER_TOKEN_BEDROCK=... (environment variable)
       or api_key: "..." (option)

    2. IAM Credentials:
       AWS_ACCESS_KEY_ID=...
       AWS_SECRET_ACCESS_KEY=...
       or access_key_id: "...", secret_access_key: "..."
    """
  end

  defp validate_aws_credentials!(%{api_key: api_key}) when is_binary(api_key), do: :ok

  defp validate_aws_credentials!(%{api_key: _}) do
    raise ArgumentError, "API key must be a non-empty string"
  end

  defp validate_aws_credentials!(aws_creds) do
    cond do
      AWSAuthAdapter.credentials?(aws_creds) and is_nil(Map.get(aws_creds, :access_key_id)) ->
        raise_missing_aws_credentials!()

      AWSAuthAdapter.credentials?(aws_creds) and is_nil(Map.get(aws_creds, :secret_access_key)) ->
        raise_missing_aws_credentials!()

      true ->
        :ok
    end
  end

  defp raise_missing_aws_credentials! do
    raise ArgumentError, """
    AWS credentials required for Bedrock. Please provide either:

    1. API Key (simplest):
       AWS_BEARER_TOKEN_BEDROCK=... (environment variable)
       or api_key: "..." (option)

    2. IAM Credentials:
       AWS_ACCESS_KEY_ID=...
       AWS_SECRET_ACCESS_KEY=...
       or access_key_id: "...", secret_access_key: "..."
    """
  end

  defp extract_region(aws_creds) do
    case aws_creds do
      %{region: r} when is_binary(r) -> r
      _ -> "us-east-1"
    end
  end

  # Cross-region inference profile prefixes.
  # See: https://docs.aws.amazon.com/bedrock/latest/userguide/inference-profiles-support.html
  @region_prefixes ["us", "eu", "ap", "apac", "ca", "au", "jp", "us-gov", "global"]

  defp inference_profile_arn(opts) do
    get_in(opts, [:provider_options, :inference_profile_arn])
  end

  # An ARN is the only Bedrock id containing "/"; it is encoded so it stays one
  # path segment, as the AWS SDKs do. Other ids are sent raw, matching recorded fixtures.
  defp path_model_id(model_id, opts) do
    case inference_profile_arn(opts) || model_id do
      "arn:" <> _ = arn -> URI.encode(arn, &URI.char_unreserved?/1)
      other -> other
    end
  end

  defp strip_region_prefix(model_id) do
    case String.split(model_id, ".", parts: 2) do
      [region, rest] when region in @region_prefixes -> rest
      _ -> model_id
    end
  end

  defp put_aws_sigv4(request, %{api_key: api_key}, endpoint, model_family)
       when is_binary(api_key) do
    {name, value} = api_key_header(api_key, endpoint, model_family)
    Req.Request.put_header(request, name, value)
  end

  defp put_aws_sigv4(request, aws_creds, endpoint, _model_family) do
    if AWSAuthAdapter.credentials?(aws_creds) do
      AWSAuthAdapter.attach_request(request, credentials: aws_creds, service: service(endpoint))
    else
      request
    end
  end

  defp sign_aws_request(finch_request, %{api_key: api_key}, _base_url, endpoint, model_family)
       when is_binary(api_key) do
    normalized_headers =
      Enum.map(finch_request.headers, fn {k, v} -> {String.downcase(k), v} end)

    headers = normalized_headers ++ [api_key_header(api_key, endpoint, model_family)]
    %{finch_request | headers: headers}
  end

  defp sign_aws_request(finch_request, aws_creds, base_url, endpoint, _model_family) do
    service = service(endpoint)

    if AWSAuthAdapter.credentials?(aws_creds) do
      %Finch.Request{
        method: method,
        path: path,
        headers: headers,
        body: body,
        query: query
      } = finch_request

      body_binary =
        case body do
          nil -> ""
          binary when is_binary(binary) -> binary
        end

      %URI{scheme: scheme, authority: authority} = URI.parse(base_url)
      url = "#{scheme}://#{authority}#{path}"
      url = if query && query != "", do: "#{url}?#{query}", else: url
      headers_map = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

      signed_headers =
        AWSAuthAdapter.sign_authorization_header(
          aws_creds,
          String.upcase(to_string(method)),
          url,
          service,
          headers: headers_map,
          payload: body_binary
        )

      %{finch_request | headers: signed_headers, body: body_binary}
    else
      finch_request
    end
  end

  defp provider_option(opts, key), do: get_in(opts, [:provider_options, key]) || opts[key]

  defp endpoint(opts), do: provider_option(opts, :endpoint) || :runtime

  defp base_url(model, opts, endpoint, region) do
    url = opts[:base_url] || model.base_url || "https://#{host(endpoint, region)}"
    String.trim_trailing(url, "/")
  end

  defp host(:mantle, region), do: "bedrock-mantle.#{region}.api.aws"
  defp host(:runtime, region), do: "bedrock-runtime.#{region}.amazonaws.com"

  defp service(:mantle), do: "bedrock-mantle"
  defp service(:runtime), do: "bedrock"

  @doc false
  def compatible_api?(opts) do
    endpoint(opts) == :mantle or provider_option(opts, :runtime_api) == :compatible
  end

  defp stream_accept(opts) do
    if compatible_api?(opts),
      do: "text/event-stream",
      else: "application/vnd.amazon.eventstream"
  end

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(%LLMDB.Model{} = model, operation, opts)
      when operation in [:chat, :object] do
    model_id = request_model_id(model)
    opts = flatten_provider_options(opts)

    if routable_model_id?(model_id) do
      use_converse = determine_use_converse(model_id, opts)

      {_path, formatter, model_family} =
        route(endpoint(opts), model, use_converse, opts[:stream] == true, opts)

      route_wire_protocol(formatter, model_family)
    else
      :provider
    end
  end

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(%LLMDB.Model{} = model) do
    case ReqLLM.Telemetry.Reasoning.hosted_model_family(model) do
      :claude -> :platform_anthropic
      _ -> :unsupported
    end
  end

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract("anthropic", _body), do: :platform_anthropic

  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, anthropic_thinking: :platform_anthropic)

  @doc false
  @spec resolved_response_builder(LLMDB.Model.t()) :: module()
  def resolved_response_builder(%LLMDB.Model{} = model) do
    if mantle_wire(model) == :responses do
      ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder
    else
      ReqLLM.Provider.Defaults.ResponseBuilder
    end
  end

  defp flatten_provider_options(opts) do
    case Keyword.get(opts, :provider_options) do
      provider_opts when is_list(provider_opts) -> Keyword.merge(opts, provider_opts)
      provider_opts when is_map(provider_opts) -> Keyword.merge(opts, Map.to_list(provider_opts))
      _provider_opts -> opts
    end
  end

  defp routable_model_id?("arn:" <> _), do: true
  defp routable_model_id?(model_id) when is_binary(model_id), do: model_family(model_id) != nil
  defp routable_model_id?(_model_id), do: false

  defp route_wire_protocol(_formatter, :converse), do: :bedrock_converse

  defp route_wire_protocol(ReqLLM.Providers.AmazonBedrock.Anthropic, _model_family),
    do: :anthropic_messages

  defp route_wire_protocol(ReqLLM.Providers.AmazonBedrock.OpenAI, _model_family),
    do: :openai_chat

  defp route_wire_protocol(ReqLLM.Providers.AmazonBedrock.Responses, _model_family),
    do: :openai_responses

  defp route_wire_protocol(ReqLLM.Providers.AmazonBedrock.Meta, _model_family),
    do: :bedrock_meta_llama

  defp route_wire_protocol(_formatter, _model_family), do: :provider

  defp route(:mantle, model, _use_converse, _stream?, opts) do
    compatible_route(model, mantle_base_path(request_model_id(model), opts))
  end

  defp route(:runtime, model, use_converse, stream?, opts) do
    if compatible_api?(opts),
      do: compatible_route(model, "/openai/v1"),
      else: native_route(model, use_converse, stream?, opts)
  end

  defp compatible_route(model, openai_base_path) do
    case mantle_wire(model) do
      :messages ->
        {"/anthropic/v1/messages", ReqLLM.Providers.AmazonBedrock.Anthropic, "anthropic"}

      :responses ->
        {openai_base_path <> "/responses", ReqLLM.Providers.AmazonBedrock.Responses, "openai"}

      :chat_completions ->
        {openai_base_path <> "/chat/completions", ReqLLM.Providers.AmazonBedrock.OpenAI, "openai"}
    end
  end

  defp native_route(model, true = _use_converse, stream?, opts) do
    model_id = request_model_id(model)
    path_id = path_model_id(model_id, opts)

    path =
      if stream?,
        do: "/model/#{path_id}/converse-stream",
        else: "/model/#{path_id}/converse"

    family_formatter = get_formatter_module(get_model_family(model_id))

    formatter =
      if function_exported?(family_formatter, :requires_converse_api?, 0) and
           call_formatter(family_formatter, :requires_converse_api?, []) do
        family_formatter
      else
        ReqLLM.Providers.AmazonBedrock.Converse
      end

    {path, formatter, :converse}
  end

  defp native_route(model, false = _use_converse, stream?, opts) do
    model_id = request_model_id(model)
    path_id = path_model_id(model_id, opts)

    path =
      if stream?,
        do: "/model/#{path_id}/invoke-with-response-stream",
        else: "/model/#{path_id}/invoke"

    family = get_model_family(model_id)
    {path, get_formatter_module(family), family}
  end

  @doc false
  def mantle_wire(model) do
    model_id = request_model_id(model)

    cond do
      get_model_family(model_id) == "anthropic" -> :messages
      mantle_responses_model?(model) -> :responses
      true -> :chat_completions
    end
  end

  defp mantle_responses_model?(model) do
    model_id = request_model_id(model)
    openai_model_id = openai_model_id(model_id)

    if mantle_chat_completions_model?(model_id, openai_model_id) do
      false
    else
      case provider_shape(model) do
        "responses" -> true
        "chat_completions" -> false
        "chat" -> false
        _ -> ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(openai_model_id)
      end
    end
  end

  defp mantle_chat_completions_model?(model_id, openai_model_id) do
    String.starts_with?(openai_model_id, "gpt-oss") or
      String.starts_with?(model_id, "google.gemma-4")
  end

  defp provider_shape(%LLMDB.Model{extra: extra}) when is_map(extra) do
    case Map.get(extra, :provider) || Map.get(extra, "provider") do
      provider when is_map(provider) -> Map.get(provider, :shape) || Map.get(provider, "shape")
      _ -> nil
    end
  end

  defp provider_shape(_), do: nil

  defp openai_model_id(model_id) do
    model_id
    |> strip_region_prefix()
    |> String.replace_prefix("openai.", "")
  end

  defp request_model_id(%LLMDB.Model{} = model), do: model.provider_model_id || model.id

  # Each model card states its bedrock-mantle base path:
  # https://docs.aws.amazon.com/bedrock/latest/userguide/model-cards.html
  defp mantle_base_path(model_id, opts) do
    provider_option(opts, :mantle_base_path) ||
      if mantle_openai_v1_model?(model_id), do: "/openai/v1", else: "/v1"
  end

  defp mantle_openai_v1_model?("openai.gpt-oss" <> _rest), do: false
  defp mantle_openai_v1_model?("openai." <> _rest), do: true
  defp mantle_openai_v1_model?("google.gemma-4" <> _rest), do: true
  defp mantle_openai_v1_model?("xai." <> _rest), do: true
  defp mantle_openai_v1_model?(_model_id), do: false

  defp route_headers(:mantle, model_family, opts), do: compatible_headers(model_family, opts)

  defp route_headers(:runtime, model_family, opts) do
    if compatible_api?(opts),
      do: compatible_headers(model_family, opts) ++ guardrail_headers(opts),
      else: native_headers(model_family, opts)
  end

  defp compatible_headers("anthropic", opts) do
    project_header("anthropic-workspace-id", opts) ++
      ReqLLM.Providers.AmazonBedrock.Anthropic.mantle_headers(opts)
  end

  defp compatible_headers(_openai, opts), do: project_header("openai-project", opts)

  defp native_headers(:converse, _opts), do: []
  defp native_headers(_model_family, opts), do: guardrail_headers(opts)

  defp put_service_tier(body, _model_family, tier) when tier in [nil, "default"], do: body

  defp put_service_tier(body, :converse, tier),
    do: Map.put(body, "serviceTier", %{"type" => tier})

  defp put_service_tier(body, _model_family, tier), do: Map.put(body, "service_tier", tier)

  defp guardrail_headers(opts) do
    case provider_option(opts, :guardrail_identifier) do
      nil ->
        []

      identifier ->
        version =
          provider_option(opts, :guardrail_version) ||
            raise ArgumentError, "guardrail_version is required when guardrail_identifier is set"

        [
          {"x-amzn-bedrock-guardrailidentifier", identifier},
          {"x-amzn-bedrock-guardrailversion", version}
        ] ++ trace_header(provider_option(opts, :guardrail_trace))
    end
  end

  defp trace_header(nil), do: []
  defp trace_header(trace), do: [{"x-amzn-bedrock-trace", String.upcase(trace)}]

  defp project_header(name, opts) do
    case provider_option(opts, :project) do
      nil -> []
      project -> [{name, project}]
    end
  end

  defp api_key_header(api_key, :mantle, "anthropic"), do: {"x-api-key", api_key}

  defp api_key_header(api_key, _endpoint, _model_family),
    do: {"authorization", "Bearer #{api_key}"}

  defp get_model_family("arn:" <> _), do: nil

  defp get_model_family(model_id) do
    model_family(model_id) ||
      raise ArgumentError, """
      Unsupported model family for: #{model_id}
      Currently supported: #{Map.keys(@model_families) |> Enum.join(", ")} (and others via Converse API)
      """
  end

  defp model_family(model_id) do
    normalized_id = strip_region_prefix(model_id)

    found_family =
      @model_families
      |> Enum.find_value(fn {prefix, _module} ->
        if String.starts_with?(normalized_id, prefix <> "."), do: prefix
      end)

    # If no family found, extract prefix as family name (e.g., "mistral" from "mistral.model-id")
    # Models without a dedicated formatter will use Converse API
    family_from_prefix =
      case String.split(normalized_id, ".", parts: 2) do
        [prefix, _rest] when prefix != "" -> prefix
        _ -> nil
      end

    found_family || family_from_prefix
  end

  defp get_embedding_formatter(model_id) do
    normalized_id = strip_region_prefix(model_id)

    result =
      @embedding_families
      |> Enum.find(fn {prefix, _module} ->
        String.starts_with?(normalized_id, prefix <> ".")
      end)

    case result do
      {family, formatter} ->
        {family, formatter}

      nil ->
        supported = Map.keys(@embedding_families) |> Enum.join(", ")

        raise InvalidParameter.exception(
                parameter:
                  "Embedding not supported for model: #{model_id}. " <>
                    "Supported embedding model families: #{supported}"
              )
    end
  end

  @impl ReqLLM.Provider
  def translate_options(operation, model, opts) do
    # Delegate to native Anthropic option translation for Anthropic models
    # This ensures we get all Anthropic-specific handling (temperature/top_p conflicts,
    # reasoning effort, etc.) for free
    model_family = get_model_family(model.provider_model_id || model.id)

    cond do
      model_family == "anthropic" ->
        # Delegate temperature/top_p translation to Anthropic provider
        {translated_opts, warnings} =
          ReqLLM.Providers.Anthropic.translate_options(operation, model, opts)

        # For Bedrock, move :thinking from top-level to additionalModelRequestFields
        translated_opts = move_thinking_to_additional_fields(translated_opts)

        {translated_opts, warnings}

      compatible_api?(opts) and mantle_responses_model?(model) ->
        ReqLLM.Providers.OpenAI.translate_options(operation, as_openai_model(model), opts)

      true ->
        # Other model families: no translation needed yet
        {opts, []}
    end
  end

  defp as_openai_model(%LLMDB.Model{} = model) do
    model_id = request_model_id(model)
    %{model | provider: :openai, id: openai_model_id(model_id), provider_model_id: nil}
  end

  @impl ReqLLM.Provider
  def tool_call_id_policy(_operation, model, opts) do
    model_id = model.provider_model_id || model.id
    use_converse = determine_use_converse(model_id, opts)
    family = get_model_family(model_id)

    cond do
      use_converse ->
        %{
          mode: :sanitize,
          invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
          max_length: 64,
          enforce_turn_boundary: true
        }

      family == "anthropic" ->
        %{
          mode: :sanitize,
          invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
          enforce_turn_boundary: true
        }

      true ->
        %{mode: :passthrough}
    end
  end

  # Move :thinking from top-level opts to additionalModelRequestFields for Bedrock
  defp move_thinking_to_additional_fields(opts), do: PlatformReasoning.move_fields(opts)

  @impl ReqLLM.Provider
  def encode_body(request) do
    request
  end

  @impl ReqLLM.Provider
  def normalize_model_id(model_id) when is_binary(model_id) do
    # Strip region prefixes from inference profile IDs for metadata lookup
    # (e.g., "us.anthropic.claude-3-sonnet" -> "anthropic.claude-3-sonnet")
    # (e.g., "au.anthropic.claude-sonnet-4-5" -> "anthropic.claude-sonnet-4-5")
    #
    # Note: This is ONLY for metadata lookup. The preserve_inference_profile? callback
    # controls whether the prefix is kept in API requests (see prepare_request/4).
    case String.split(model_id, ".", parts: 3) do
      [possible_region, _provider, _rest] when possible_region in @region_prefixes ->
        [_region, rest] = String.split(model_id, ".", parts: 2)
        rest

      _ ->
        model_id
    end
  end

  defp get_formatter_module(model_family) do
    case Map.fetch(@model_families, model_family) do
      {:ok, module} ->
        module

      :error ->
        # Models without a dedicated formatter use Converse API
        ReqLLM.Providers.AmazonBedrock.Converse
    end
  end

  # Response decoding
  @impl ReqLLM.Provider
  def decode_response({req, %{status: 200} = resp}) do
    # Check if we're using Converse API
    formatter =
      if req.options[:use_converse] do
        ReqLLM.Providers.AmazonBedrock.Converse
      else
        req.options[:response_formatter] || get_formatter_module(req.options[:model_family])
      end

    parsed_body = ensure_parsed_body(resp.body)

    # Let the formatter handle model-specific parsing
    case formatter.parse_response(parsed_body, req.options) do
      {:ok, formatted_response} ->
        formatted_response = apply_guardrail_action(formatted_response, parsed_body)
        {req, %{resp | body: formatted_response}}

      {:error, reason} ->
        {req,
         Error.API.Response.exception(
           reason: reason,
           status: 200,
           response_body: resp.body
         )}
    end
  end

  def decode_response({req, resp}) do
    err =
      ReqLLM.Error.API.Response.exception(
        reason: error_reason(resp.status, req.options),
        status: resp.status,
        response_body: resp.body
      )

    {req, err}
  end

  defp apply_guardrail_action(response, %{"amazon-bedrock-guardrailAction" => "INTERVENED"}),
    do: %{response | finish_reason: :content_filter}

  defp apply_guardrail_action(response, _body), do: response

  # A native request body is the declared model's; Bedrock validates it against
  # the model the profile serves and says only "schema violations" when they
  # differ. Converse bodies are model-agnostic, so a 400 there is something else.
  defp error_reason(400, %{inference_profile_arn: arn, model: model_id, use_converse: false})
       when is_binary(arn) do
    "Bedrock API error (the body was built in #{model_id}'s native format and sent through #{arn}; " <>
      "a 400 here usually means the profile serves another model)"
  end

  defp error_reason(_status, _options), do: "Bedrock API error"

  defp decode_embedding_response({req, %{status: 200} = resp}) do
    if req.private[:llm_fixture_replay] do
      {req, inject_usage_from_headers(resp)}
    else
      parsed_body = ensure_parsed_body(resp.body)
      model_family = req.options[:model_family]
      formatter = Map.get(@embedding_families, model_family)

      if function_exported?(formatter, :parse_embedding_response, 1) do
        case call_formatter(formatter, :parse_embedding_response, [parsed_body]) do
          {:ok, normalized_response} ->
            {req, inject_usage_from_headers(%{resp | body: normalized_response})}

          {:error, error} ->
            {req, error}
        end
      else
        {req, ReqLLM.Error.API.Response.exception(reason: "Unsupported embedding model family")}
      end
    end
  end

  defp decode_embedding_response({req, resp}) do
    err =
      Error.API.Response.exception(
        reason: "Bedrock embedding API error",
        status: resp.status,
        response_body: resp.body
      )

    {req, err}
  end

  defp inject_usage_from_headers(%{body: body, headers: headers} = resp)
       when is_map(body) do
    case get_header_value(headers, "x-amzn-bedrock-input-token-count") do
      nil ->
        resp

      count_str ->
        case Integer.parse(count_str) do
          {count, _} ->
            usage = %{"prompt_tokens" => count, "total_tokens" => count}
            %{resp | body: Map.put(body, "usage", usage)}

          :error ->
            resp
        end
    end
  end

  defp inject_usage_from_headers(resp), do: resp

  defp get_header_value(headers, key) when is_map(headers) do
    case Map.get(headers, key) do
      [value | _] -> value
      _ -> nil
    end
  end

  defp get_header_value(headers, key) when is_list(headers) do
    case List.keyfind(headers, key, 0) do
      {_, [value | _]} -> value
      {_, value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp get_header_value(_, _), do: nil

  @impl ReqLLM.Provider
  def thinking_constraints do
    # AWS Bedrock requires temperature=1.0 when extended thinking is enabled
    # and max_tokens > thinking.budget_tokens (4000 for :low effort)
    # See: https://docs.claude.com/en/docs/build-with-claude/extended-thinking
    %{required_temperature: 1.0, min_max_tokens: 4001}
  end

  defp put_structured_output_mode(opts, "anthropic"),
    do:
      Keyword.put(
        opts,
        :anthropic_structured_output_mode,
        AdapterHelpers.structured_output_mode(opts)
      )

  defp put_structured_output_mode(opts, _model_family),
    do: Keyword.put(opts, :anthropic_structured_output_mode, :auto)

  # Remove thinking from additional_model_request_fields after Options.process if needed
  # This is necessary because translate_options can't modify provider_options (they get restored)
  defp maybe_clean_thinking_after_translation(opts, model_family, operation) do
    if model_family == "anthropic" do
      # Delegate to shared PlatformReasoning module
      PlatformReasoning.maybe_clean_thinking_after_translation(opts, operation)
    else
      opts
    end
  end

  defp with_family_formatter(opts, model_id),
    do: Keyword.put(opts, :formatter_module, get_formatter_module(get_model_family(model_id)))

  defp call_formatter(formatter, function, args) do
    apply(formatter, function, args)
  end

  # Private helper: Determine whether to use Converse API
  defp determine_use_converse(model_id, opts) do
    not compatible_api?(opts) and runtime_use_converse?(model_id, opts)
  end

  defp runtime_use_converse?(model_id, opts) do
    # Check if model's formatter requires Converse API
    model_family = get_model_family(model_id)
    formatter = get_formatter_module(model_family)

    requires_converse =
      function_exported?(formatter, :requires_converse_api?, 0) &&
        call_formatter(formatter, :requires_converse_api?, [])

    # Check if formatter is Converse (fallback for unsupported families)
    is_fallback_to_converse = formatter == ReqLLM.Providers.AmazonBedrock.Converse

    use_converse_opt = provider_option(opts, :use_converse)

    case use_converse_opt do
      true ->
        true

      false ->
        false

      nil ->
        has_tools = opts[:tools] != nil and opts[:tools] != []
        has_tool_search = is_map(provider_option(opts, :tool_search))

        cond do
          requires_converse or is_fallback_to_converse ->
            true

          has_tool_search ->
            false

          true ->
            has_tools
        end
    end
  end

  @impl ReqLLM.Provider
  def credential_missing?(%ArgumentError{message: msg}) when is_binary(msg) do
    String.contains?(msg, "AWS credentials required for Bedrock")
  end

  def credential_missing?(_), do: false
end

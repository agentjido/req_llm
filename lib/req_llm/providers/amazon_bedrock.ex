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

  import ReqLLM.Providers.AmazonBedrock.Endpoint, only: [endpoint: 1]
  import ReqLLM.Providers.AmazonBedrock.ModelFamily, only: [request_model_id: 1]

  import ReqLLM.Providers.AmazonBedrock.Routing,
    only: [
      determine_use_converse: 2,
      flatten_provider_options: 1,
      routable_model_id?: 1,
      route: 5,
      route_wire_protocol: 2
    ]

  alias ReqLLM.Providers.AmazonBedrock.Endpoint
  alias ReqLLM.Providers.AmazonBedrock.ModelFamily
  alias ReqLLM.Providers.AmazonBedrock.Options
  alias ReqLLM.Providers.AmazonBedrock.RequestPreparation
  alias ReqLLM.Providers.AmazonBedrock.ResponseDecoder
  alias ReqLLM.Providers.AmazonBedrock.Routing
  alias ReqLLM.Providers.AmazonBedrock.StreamDecoder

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

  def default_base_url do
    "https://bedrock-runtime.{region}.amazonaws.com"
  end

  @impl ReqLLM.Provider
  def prepare_request(operation, model_input, input, opts),
    do: RequestPreparation.prepare_request(operation, model_input, input, opts)

  @doc false
  defdelegate prepare_planned_request(plan, input), to: RequestPreparation

  @impl ReqLLM.Provider
  def stream_protocol_parser(_model, opts) do
    if compatible_api?(opts),
      do: &ReqLLM.Provider.parse_stream_protocol/2,
      else: &parse_stream_protocol/2
  end

  @impl ReqLLM.Provider

  def parse_stream_protocol(chunk, buffer), do: StreamDecoder.parse_stream_protocol(chunk, buffer)

  @impl ReqLLM.Provider

  def decode_stream_event(event, model), do: StreamDecoder.decode_stream_event(event, model)

  @impl ReqLLM.Provider

  def init_stream_state(model), do: StreamDecoder.init_stream_state(model)

  @impl ReqLLM.Provider

  def decode_stream_event(event, model, state),
    do: StreamDecoder.decode_stream_event(event, model, state)

  @impl ReqLLM.Provider

  def flush_stream_state(model, state), do: StreamDecoder.flush_stream_state(model, state)

  # Note: pre_validate_options is not yet a formal Provider callback
  # It's called by Options.process/4 if the provider exports it

  def pre_validate_options(operation, model, opts),
    do: Options.pre_validate_options(operation, model, opts)

  @impl ReqLLM.Provider

  def extract_usage(body, model), do: ResponseDecoder.extract_usage(body, model)

  def wrap_response(%ReqLLM.Providers.AmazonBedrock.Response{} = already_wrapped) do
    already_wrapped
  end

  def wrap_response(data) when is_map(data) do
    %ReqLLM.Providers.AmazonBedrock.Response{payload: data}
  end

  def wrap_response(data), do: data

  @doc false

  def compatible_api?(opts), do: Endpoint.compatible_api?(opts)

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.RequestPlan.wire_protocol()
  def resolved_wire_protocol(model, operation, opts) do
    resolved_protocol(model, operation, opts).wire_protocol
  end

  @doc false
  def resolved_protocol(model, operation, opts, source \\ nil)

  def resolved_protocol(model, operation, opts, source) when operation in [:chat, :object] do
    model_id = request_model_id(model)

    with true <- routable_model_id?(model_id),
         {:ok, normalized, _warnings} <-
           ReqLLM.Provider.Options.routing_options(__MODULE__, operation, model, opts, source),
         true <- Keyword.keyword?(Keyword.get(normalized, :provider_options, [])),
         opts = flatten_provider_options(normalized),
         endpoint when endpoint in [:runtime, :mantle] <- endpoint(opts),
         true <- opts[:use_converse] in [nil, true, false],
         true <- is_nil(opts[:mantle_base_path]) or is_binary(opts[:mantle_base_path]) do
      converse? = determine_use_converse(model_id, opts)

      {_, formatter, family} =
        selected = route(endpoint, model, converse?, opts[:stream] == true, opts)

      wire = route_wire_protocol(formatter, family)

      %{
        wire_protocol: wire,
        provider_route: selected,
        protocol_parser: stream_protocol_parser(model, opts),
        stream_decoder:
          if(wire == :openai_responses, do: __MODULE__.Responses, else: StreamDecoder)
      }
    else
      _ -> %{wire_protocol: :provider, stream_decoder: __MODULE__}
    end
  end

  def resolved_protocol(_model, _operation, _opts, _source),
    do: %{wire_protocol: :provider, stream_decoder: __MODULE__}

  @doc false
  defdelegate resolved_response_builder(model, wire), to: ReqLLM.Providers.OpenAI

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

  @doc false
  @spec resolved_availability_requirement((atom() -> term())) :: tuple()
  def resolved_availability_requirement(option) do
    api_key = option.(:api_key) || System.get_env("AWS_BEARER_TOKEN_BEDROCK")
    access_key_id = option.(:access_key_id) || System.get_env("AWS_ACCESS_KEY_ID")
    secret_access_key = option.(:secret_access_key) || System.get_env("AWS_SECRET_ACCESS_KEY")

    {:any, [{:value, api_key}, {:all, [{:value, access_key_id}, {:value, secret_access_key}]}]}
  end

  @doc false
  @spec resolved_doctor_requirement() :: tuple()
  def resolved_doctor_requirement do
    {:any,
     [
       {:value, System.get_env("AWS_BEARER_TOKEN_BEDROCK")},
       {:all,
        [
          {:value, System.get_env("AWS_ACCESS_KEY_ID")},
          {:value, System.get_env("AWS_SECRET_ACCESS_KEY")}
        ]}
     ]}
  end

  @doc false

  def mantle_wire(model), do: Routing.mantle_wire(model)

  @impl ReqLLM.Provider

  def translate_options(operation, model, opts),
    do: Options.translate_options(operation, model, opts)

  @impl ReqLLM.Provider

  def tool_call_id_policy(operation, model, opts),
    do: Options.tool_call_id_policy(operation, model, opts)

  @impl ReqLLM.Provider
  def normalize_model_id(model_id) when is_binary(model_id),
    do: ModelFamily.normalize_model_id(model_id)

  @impl ReqLLM.Provider
  def decode_response(req, resp), do: ResponseDecoder.decode_response(req, resp)

  @impl ReqLLM.Provider
  def thinking_constraints do
    %{required_temperature: 1.0, min_max_tokens: 4001}
  end

  @impl ReqLLM.Provider
  def credential_missing?(%ArgumentError{message: msg}) when is_binary(msg) do
    String.contains?(msg, "AWS credentials required for Bedrock")
  end

  def credential_missing?(_), do: false
end

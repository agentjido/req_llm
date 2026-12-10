defmodule ReqLLM.Providers.Azure do
  @moduledoc """
  Azure AI provider implementation.

  Supports Azure's AI services for accessing models from multiple families:

  ### OpenAI Models
  - GPT-4o, GPT-4, GPT-3.5 Turbo
  - Reasoning models (o1, o3 series)
  - Text embedding models

  ### Anthropic Claude Models
  - Claude 3 Opus, Sonnet, Haiku
  - Claude 3.5 Sonnet
  - Extended thinking/reasoning support

  ## Capabilities

  - Text generation (chat completions / messages)
  - Streaming responses with usage tracking
  - Tool calling (function calling)
  - Embeddings generation (OpenAI models only)
  - Image generation and editing (gpt-image models only)
  - Multi-modal inputs (text and images)
  - Structured output generation
  - Extended thinking (Claude models)
  - Decision evaluation (Microsoft-Decision models)

  ## Key Differences from Direct Provider APIs

  1. **Custom endpoints**: Each Azure resource has a unique base URL.
     Azure supports two endpoint formats, auto-detected from the domain:

     - **Azure OpenAI Service** (`.cognitiveservices.azure.com` or `.openai.azure.com`):
       URL: `/deployments/{deployment}/chat/completions?api-version={version}`
       Model determined by deployment name in URL path.

  2. **API key authentication**: Uses `api-key` header for all model families

  3. **Bearer token authentication**: Prefix api_key with `"Bearer "` to use `Authorization: Bearer` header

  4. **Deployment names**: The deployment name is used either in the URL path
     (traditional) or in the request body (Foundry format)

  5. **No model field in body**: The deployment ID in the URL determines the model
     - **Azure AI Foundry** (`.services.ai.azure.com`):
       URL: `/models/chat/completions?api-version={version}`
       Model specified in request body (deployment name used).

  ## Authentication

  Environment variables are resolved by model family:

      # For OpenAI models (GPT, o1, o3, etc.)
      export AZURE_OPENAI_API_KEY=your-api-key
      export AZURE_OPENAI_BASE_URL=https://your-openai-resource.openai.azure.com/openai

      # For Anthropic models (Claude)
      export AZURE_ANTHROPIC_API_KEY=your-api-key
      export AZURE_ANTHROPIC_BASE_URL=https://your-anthropic-resource.openai.azure.com/openai

      # For Mistral models (mistral-*)
      export AZURE_MISTRAL_API_KEY=your-api-key
      export AZURE_MISTRAL_BASE_URL=https://your-mistral-resource.services.ai.azure.com

      # Universal fallbacks (if all models share the same Azure resource)
      export AZURE_API_KEY=your-api-key
      export AZURE_BASE_URL=https://your-resource.openai.azure.com/openai

      # Or pass directly in options (Azure OpenAI Service format)
      ReqLLM.generate_text(
        "azure:gpt-4o",
        "Hello!",
        api_key: "your-api-key",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-gpt4-deployment"
      )

      # Using Bearer token authentication (e.g., Entra ID / Azure AD tokens)
      ReqLLM.generate_text(
        "azure:gpt-4o",
        "Hello!",
        api_key: "Bearer eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9...",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-gpt4-deployment"
      )
      
      # Azure AI Foundry format (auto-detected from domain)
      ReqLLM.generate_text(
        "azure:deepseek-v3",
        "Hello!",
        api_key: "your-api-key",
        base_url: "https://my-resource.services.ai.azure.com",
        deployment: "deepseek-v3"
      )

      # Azure OpenAI v1 GA API (auto-detected from /openai/v1 path).
      # No api-version parameter; deployment name is sent in the request body.
      # See https://learn.microsoft.com/azure/ai-services/openai/api-version-lifecycle
      ReqLLM.generate_text(
        "azure:gpt-5.3-chat",
        "Hello!",
        api_key: "your-api-key",
        base_url: "https://my-resource.openai.azure.com/openai/v1",
        deployment: "gpt-5.3-chat"
      )

  ## Examples

      # Basic usage
      {:ok, response} = ReqLLM.generate_text(
        "azure:gpt-4o",
        "What is Elixir?",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-gpt4-deployment"
      )

      # Streaming
      {:ok, response} = ReqLLM.stream_text(
        "azure:gpt-4o",
        "Tell me a story",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-gpt4-deployment"
      )

      # With tools
      tools = [%ReqLLM.Tool{name: "get_weather", ...}]
      {:ok, response} = ReqLLM.generate_text(
        "azure:gpt-4o",
        "What's the weather?",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-gpt4-deployment",
        tools: tools
      )

      # Embeddings
      {:ok, embedding} = ReqLLM.generate_embedding(
        "azure:text-embedding-3-small",
        "Hello world",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-embedding-deployment"
      )

      # Image generation (gpt-image models)
      {:ok, response} = ReqLLM.generate_image(
        "azure:gpt-image-1",
        "A watercolor painting of a lighthouse",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-image-deployment",
        size: "1024x1024"
      )

      # Image editing (multipart, gpt-image models)
      {:ok, response} = ReqLLM.generate_image(
        "azure:gpt-image-1",
        "Make the sky stormy",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-image-deployment",
        source_image: File.read!("lighthouse.png")
      )

      # OpenAI reasoning models (o1, o3, o4-mini)
      {:ok, response} = ReqLLM.generate_text(
        "azure:o1",
        "Solve this complex math problem step by step...",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-o1-deployment",
        max_tokens: 8000,
        provider_options: [reasoning_effort: "high"]
      )

      # Claude with extended thinking
      {:ok, response} = ReqLLM.generate_text(
        "azure:claude-3-5-sonnet-20241022",
        "Analyze this complex problem...",
        base_url: "https://my-resource.openai.azure.com/openai",
        deployment: "my-claude-deployment",
        thinking: %{type: "enabled", budget_tokens: 10000},
        max_tokens: 4096
      )

  ## Deployment Configuration

  Azure uses deployment names to route requests to specific model instances.
  If no deployment is specified, the model ID is used as a default (with a warning).

  To find your deployment name:
  1. Go to Azure OpenAI Studio (https://oai.azure.com/)
  2. Navigate to "Deployments"
  3. Copy the deployment name (e.g., "gpt-4o-prod", "claude-sonnet")

  ## Error Handling

  Common error scenarios:
  - Missing API key: Set `AZURE_API_KEY` (or family-specific: `AZURE_OPENAI_API_KEY`, `AZURE_ANTHROPIC_API_KEY`)
  - Missing base URL: Set `AZURE_BASE_URL` (or family-specific: `AZURE_OPENAI_BASE_URL`, `AZURE_ANTHROPIC_BASE_URL`)
  - Invalid deployment: Ensure the deployment name matches your Azure resource
  - Unsupported API version: Check Azure documentation for supported versions

  ## Extending for New Model Families

  Azure hosts multiple model families (OpenAI GPT, Anthropic Claude). To add
  support for a new model family:

  1. Create a formatter module under `ReqLLM.Providers.Azure.*` (see `Azure.OpenAI`
     or `Azure.Anthropic` as examples)
  2. Add the model prefix to the `@model_families` map in
     `lib/req_llm/providers/azure/model_family.ex`
  3. Handle any family-specific endpoint paths in `get_chat_endpoint_path/5` in
     `lib/req_llm/providers/azure/endpoints.ex`
  4. Add family-specific headers in `get_anthropic_headers/2` in
     `lib/req_llm/providers/azure/auth.ex` if needed
  """

  use ReqLLM.Provider,
    id: :azure,
    default_base_url: "",
    default_env_key: "AZURE_API_KEY"

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [effective_model_id: 1, formatter_wire_protocol: 1, get_formatter: 2, model_family: 1]

  alias ReqLLM.Providers.Azure.Endpoints
  alias ReqLLM.Providers.Azure.Options
  alias ReqLLM.Providers.Azure.RequestPreparation
  alias ReqLLM.Providers.Azure.ResponseDecoder
  alias ReqLLM.Providers.Azure.StreamDecoder
  alias ReqLLM.Providers.Azure.StreamRequest

  @anthropic_version "2023-06-01"

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["typesafe_systemone"]

  @provider_schema [
    api_version: [
      type: :string,
      doc:
        "Azure OpenAI API version. Defaults to '2024-05-01-preview' for Foundry endpoints, '2025-04-01-preview' for traditional Azure OpenAI."
    ],
    anthropic_version: [
      type: :string,
      default: @anthropic_version,
      doc: "Anthropic API version for Claude models (e.g., '2023-06-01')"
    ],
    deployment: [
      type: :string,
      doc: "Azure deployment name (overrides model.id for URL construction)"
    ],
    service_tier: [
      type: {:in, ["auto", "default", "priority"]},
      doc:
        "Service tier for request prioritization (OpenAI models only). " <>
          "'auto' uses deployment setting, 'default' for standard, 'priority' for priority processing."
    ],
    dimensions: [
      type: :pos_integer,
      doc: "Dimensions for embedding models (e.g., text-embedding-3-small supports 512-1536)"
    ],
    encoding_format: [
      type: :string,
      doc: "Format for embedding output (float, base64)"
    ],
    anthropic_prompt_cache: [
      type: :boolean,
      doc: "Enable Anthropic prompt caching for Claude models on Azure"
    ],
    anthropic_prompt_cache_ttl: [
      type: :string,
      doc: "TTL for cache (\"1h\" for one hour; omit for default ~5m)"
    ],
    additional_model_request_fields: [
      type: :map,
      doc:
        "Additional model-specific request fields (e.g., thinking config for Claude extended thinking)"
    ],
    # OpenAI-specific options - passed through to Azure.OpenAI formatter
    # These use loose validation (type: :any); actual validation happens at the API level
    response_format: [
      type: :any,
      doc: "Response format configuration (OpenAI models only)"
    ],
    openai_structured_output_mode: [
      type: :any,
      doc:
        "Structured output strategy for OpenAI models. Azure currently honors `:tool_strict`, " <>
          "which sends the `structured_output` tool with `strict: true` and " <>
          "`parallel_tool_calls: false`. Other values keep the non-strict tool."
    ],
    openai_parallel_tool_calls: [
      type: :any,
      doc: "Parallel tool calls setting for OpenAI models"
    ],
    max_completion_tokens: [
      type: :any,
      doc: "Maximum completion tokens (OpenAI reasoning models)"
    ],
    max_output_tokens: [
      type: :any,
      doc: "Maximum output tokens (OpenAI Responses API models)"
    ],
    include: [
      type: {:list, :string},
      doc:
        "Responses API include values, such as reasoning.encrypted_content for reasoning signatures or web_search_call.action.sources for the sources a web search consulted (OpenAI Responses API models only)"
    ],
    reasoning_summary: [
      type: {:or, [:string, {:in, [:auto, :concise, :detailed]}]},
      doc:
        "Controls whether the model returns a human-readable summary of its reasoning (auto, concise, detailed). OpenAI Responses API models only."
    ],
    reasoning_context: [
      type: {:or, [{:in, [:current_turn, :all_turns]}, {:in, ["current_turn", "all_turns"]}]},
      doc:
        "Which earlier reasoning items the model renders into context (current_turn or all_turns). OpenAI Responses API models only."
    ],
    context_management: [
      type: {:list, {:or, [{:map, {:or, [:atom, :string]}, :any}, :keyword_list]}},
      doc:
        "Responses API context_management entries, such as [%{type: \"compaction\", compact_threshold: 200_000}] for server-side compaction. OpenAI Responses API models only."
    ],
    store: [
      type: :boolean,
      doc:
        "Whether to store responses for multi-turn chaining via previous_response_id. Set to false for stateless replay. OpenAI Responses API models only."
    ],
    previous_response_id: [
      type: :string,
      doc:
        "Previous response ID to continue from, for chaining or compaction. OpenAI Responses API models only."
    ],
    prompt_cache_key: [
      type: :string,
      doc: "Stable key for prompt-cache matching. OpenAI Responses API models only."
    ],
    verbosity: [
      type: {:or, [:atom, :string]},
      doc:
        "Constrains the verbosity of the model's response. Supported values: 'low', 'medium', 'high'. Defaults to 'medium'. (OpenAI models only)"
    ],
    openai_logprobs: [
      type: :boolean,
      doc: "Whether to return log probabilities of output tokens"
    ],
    openai_top_logprobs: [
      type: {:in, 0..20},
      doc:
        "Number of most likely tokens to return at each position (0–20, requires openai_logprobs: true)"
    ]
  ]

  @doc """
  Prepares a request for Azure AI services.

  Routes to the appropriate formatter (OpenAI or Anthropic) based on model family.

  ## Operations

  - `:chat` - Text generation via chat completions or messages endpoint
  - `:object` - Structured output generation (uses tools for OpenAI, native for Claude)
  - `:embedding` - Vector embeddings (OpenAI embedding models only)
  - `:image` - Image generation and editing (gpt-image models only)
  - `:evaluate` - Decision evaluation via Microsoft's Foundry SystemOne endpoint
  """
  @impl ReqLLM.Provider

  def prepare_request(operation, model_spec, input, opts),
    do: RequestPreparation.prepare_request(operation, model_spec, input, opts)

  @doc """
  Attaches Azure-specific authentication and pipeline steps to a request.

  Authentication is determined by the api_key format:
  - If api_key starts with "Bearer ", uses `Authorization: Bearer` header
  - Otherwise, uses `api-key` header for OpenAI models, `x-api-key` for Claude

  Also adds model-family specific headers (e.g., `anthropic-version` for Claude models).
  """
  @impl ReqLLM.Provider

  def attach(request, model_input, user_opts),
    do: RequestPreparation.attach(request, model_input, user_opts)

  @doc """
  Pass-through encoding - body is pre-encoded by formatters in `prepare_request`.

  This follows the same pattern as Amazon Bedrock where the model-family-specific
  formatter handles body encoding during request preparation.
  """
  @impl ReqLLM.Provider
  def encode_body(request) do
    request
  end

  @doc """
  Decodes Azure API responses using the appropriate model-family formatter.

  Routes to `Azure.OpenAI.parse_response/3` or `Azure.Anthropic.parse_response/3`
  based on the model. Handles both successful responses and error extraction.
  """
  @impl ReqLLM.Provider

  def decode_response({request, response}),
    do: ResponseDecoder.decode_response({request, response})

  @doc """
  Builds a Finch request for streaming responses.

  Constructs the appropriate endpoint URL based on model family and adds
  Azure-specific headers (`api-key`, `anthropic-version` for Claude).
  """
  @impl ReqLLM.Provider

  def attach_stream(model, context, opts, finch_name),
    do: StreamRequest.attach_stream(model, context, opts, finch_name)

  @doc """
  Decodes Server-Sent Events for streaming responses.

  Delegates to the appropriate model-family formatter for SSE parsing.
  """
  @impl ReqLLM.Provider

  def init_stream_state(model), do: StreamDecoder.init_stream_state(model)

  @impl ReqLLM.Provider
  def decode_stream_event(event, model), do: StreamDecoder.decode_stream_event(event, model)

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, state),
    do: StreamDecoder.decode_stream_event(event, model, state)

  @impl ReqLLM.Provider
  def flush_stream_state(model, state), do: StreamDecoder.flush_stream_state(model, state)

  @doc """
  Extracts usage/token information from API responses.

  Delegates to the model-family formatter for provider-specific usage extraction.
  """
  @impl ReqLLM.Provider

  def extract_usage(body, model), do: ResponseDecoder.extract_usage(body, model)

  @doc """
  Translates ReqLLM options to provider-specific format.

  Delegates to `OpenAI.translate_options/3` for GPT models or
  `Anthropic.translate_options/3` for Claude models to handle
  model-specific parameter requirements.
  """
  @impl ReqLLM.Provider

  def translate_options(operation, model, opts),
    do: Options.translate_options(operation, model, opts)

  @impl ReqLLM.Provider
  def tool_call_id_policy(operation, model, opts),
    do: Options.tool_call_id_policy(operation, model, opts)

  @doc """
  Pre-validates and transforms options before request building.

  Delegates to the model-specific formatter (Azure.OpenAI or Azure.Anthropic).
  This handles model-specific requirements like reasoning parameter translation.

  `openai_logprobs` and `openai_top_logprobs` are only sent on Azure OpenAI Chat
  Completions. Other Azure paths (Responses API, Claude, embeddings, images)
  emit a warning and drop the options instead of rejecting the request.

  Note: This is not yet a formal Provider callback but is called by
  Options.process/4 if the provider exports it.
  """

  def pre_validate_options(operation, model, opts),
    do: Options.pre_validate_options(operation, model, opts)

  @doc """
  Returns thinking constraints for extended thinking support.

  Azure hosts both OpenAI and Anthropic models with different constraints:
  - Claude models require temperature=1.0 for extended thinking (enforced in
    `Azure.Anthropic.pre_validate_options/3`)
  - OpenAI reasoning models (o1, o3, o4) use `reasoning_effort` parameter,
    not the extended thinking protocol

  Returns `:none` since there are no *universal* constraints that apply to all
  Azure models. Model-family-specific constraints are enforced in the respective
  formatter modules during `pre_validate_options`.
  """
  @impl ReqLLM.Provider
  def thinking_constraints do
    :none
  end

  @doc """
  Checks if an error indicates missing Azure credentials.

  Returns true if the error message mentions AZURE_OPENAI_API_KEY or api_key.
  """
  @impl ReqLLM.Provider
  def credential_missing?(%ArgumentError{message: msg}) when is_binary(msg) do
    String.contains?(msg, "AZURE_OPENAI_API_KEY") or
      String.contains?(msg, "api_key")
  end

  def credential_missing?(_), do: false

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(%LLMDB.Model{} = model, operation, _opts)
      when operation in [:chat, :object] do
    model_id = effective_model_id(model)

    if is_binary(model_id) and model_family(model_id) do
      model_id |> get_formatter(model) |> formatter_wire_protocol()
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
      :openai -> :openai_or_thinking
      _ -> :unsupported
    end
  end

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(model_family, _body)
      when model_family in ["gpt", "text-embedding", "o1", "o3", "o4", "deepseek", "mai-ds"],
      do: :openai_or_thinking

  def resolved_request_reasoning_contract("claude", _body), do: :platform_anthropic

  def resolved_request_reasoning_contract(_model_family, body) do
    ReqLLM.Telemetry.Reasoning.body_contract(body,
      openai_reasoning: :openai_or_thinking,
      anthropic_thinking: :platform_anthropic
    )
  end

  @doc false
  @spec resolved_image_streaming?() :: true
  def resolved_image_streaming?, do: true

  @api_key_env_vars [
    "AZURE_API_KEY",
    "AZURE_OPENAI_API_KEY",
    "AZURE_ANTHROPIC_API_KEY",
    "AZURE_DEEPSEEK_API_KEY",
    "AZURE_MAI_API_KEY"
  ]

  @base_url_env_vars [
    "AZURE_BASE_URL",
    "AZURE_OPENAI_BASE_URL",
    "AZURE_ANTHROPIC_BASE_URL",
    "AZURE_DEEPSEEK_BASE_URL",
    "AZURE_MAI_BASE_URL"
  ]

  @doc false
  @spec resolved_availability_requirement((atom() -> term())) :: tuple()
  def resolved_availability_requirement(option) do
    api_key =
      option.(:api_key) ||
        Application.get_env(:req_llm, :azure_api_key) ||
        Enum.find_value(@api_key_env_vars, &ReqLLM.Provider.Utils.present_env/1)

    base_url =
      option.(:base_url) ||
        Application.get_env(:req_llm, :azure, []) |> Keyword.get(:base_url) ||
        Enum.find_value(@base_url_env_vars, &ReqLLM.Provider.Utils.present_env/1)

    {:all, [{:value, api_key}, {:value, base_url}]}
  end

  @doc false
  @spec resolved_doctor_requirement() :: tuple()
  def resolved_doctor_requirement do
    base_url =
      case Application.get_env(:req_llm, :azure, []) do
        config when is_list(config) -> Keyword.get(config, :base_url)
        config when is_map(config) -> Map.get(config, :base_url) || Map.get(config, "base_url")
        _config -> nil
      end

    {:all,
     [
       {:any,
        [
          {:value, Application.get_env(:req_llm, :azure_api_key)}
          | Enum.map(@api_key_env_vars, &{:value, System.get_env(&1)})
        ]},
       {:any, [{:value, base_url} | Enum.map(@base_url_env_vars, &{:value, System.get_env(&1)})]}
     ]}
  end

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:image]

  @doc false
  def uses_foundry_format?(base_url), do: Endpoints.uses_foundry_format?(base_url)

  @doc false
  def uses_v1_ga_format?(base_url), do: Endpoints.uses_v1_ga_format?(base_url)
end

defmodule ReqLLM.Providers.OpenAI do
  @moduledoc """
  OpenAI provider implementation with multi-driver architecture for Chat, Responses, Decisions,
  and Images APIs.

  ## Architecture

  This provider uses a metadata-driven routing system to dispatch requests to specialized
  API drivers:

  - **ChatAPI** (`ReqLLM.Providers.OpenAI.ChatAPI`) - Handles `/v1/chat/completions` endpoint
    for models like GPT-4, GPT-3.5, and other chat-based models.

  - **ResponsesAPI** (`ReqLLM.Providers.OpenAI.ResponsesAPI`) - Handles `/v1/responses` endpoint
    for models such as GPT-4.1, GPT-4o, o-series, and GPT-5.

  - **DecisionsAPI** (`ReqLLM.Providers.OpenAI.DecisionsAPI`) - Handles `/v1/decisions` for
    provider-neutral evaluation calls.

  - **ImagesAPI** (`ReqLLM.Providers.OpenAI.ImagesAPI`) - Handles `/v1/images/generations` endpoint
    for image generation models (DALL-E 2, DALL-E 3, gpt-image-*). A thin adapter over
    `ReqLLM.Images.OpenAICompatible`, the codec shared with every provider that speaks the
    same wire format.

  The provider automatically routes requests based on the operation type and model metadata:
  - `:image` operations → uses ImagesAPI driver
  - `:chat` operations with `"api": "responses"` → uses ResponsesAPI driver
  - `:chat` operations (default) → uses ChatAPI driver

  ## Capabilities

  ### Chat Completions API (ChatAPI)
  - Text generation with GPT models
  - Streaming responses with usage tracking
  - Tool calling (function calling)
  - Multi-modal inputs (text and images)
  - Embeddings generation
  - Full OpenAI Chat API compatibility

  ### Responses API (ResponsesAPI)
  - Extended reasoning for o-series and GPT-5 models
  - Reasoning effort control (minimal, low, medium, high)
  - Reasoning summary control (`:auto`, `:concise`, `:detailed`)
  - Streaming with reasoning token tracking
  - Tool calling with responses-specific format
  - Enhanced usage metrics including `:reasoning_tokens`

  ### Images API (ImagesAPI)
  - Image generation and edit with gpt-image-* models
  - Multiple output formats: PNG, JPEG, WebP (gpt-image-* only)
  - Size and aspect ratio control
  - gpt-image quality tiers (`:auto`, `:low`, `:medium`, `:high`), `:background`
    (`:transparent` needs PNG or WebP output), `:moderation`, `:output_compression`
    (JPEG/WebP), and `:input_fidelity` on edits
  - Quality and style options (DALL-E 3); `response_format: :url` is DALL-E only
  - Returns images as `ReqLLM.Message.ContentPart` with `:image` or `:image_url` type
  - Streaming generation via `ReqLLM.stream_image/3` (gpt-image-* only): preview
    frames with `:partial_images`, then the final image; edits do not stream

  ## Explicit Prompt Caching

  GPT-5.6 and later models support explicit cache breakpoints. Add
  `prompt_cache_breakpoint` to content-part metadata and configure the request-wide
  policy through provider options:

      cached_part =
        ReqLLM.Message.ContentPart.text("Stable instructions", %{
          prompt_cache_breakpoint: %{mode: "explicit"}
        })

      ReqLLM.generate_text(model, ReqLLM.Context.user([cached_part]),
        provider_options: [
          prompt_cache_key: "tenant:acme:instructions-v1",
          prompt_cache_options: %{mode: "explicit", ttl: "30m"}
        ]
      )

  Both the Chat Completions API and Responses API support these options.

  ## Usage Normalization

  Chat and Responses drivers normalize usage metrics to provide consistent field names:

  - `:reasoning_tokens` - Primary field for reasoning token count (ResponsesAPI)
  - `:reasoning` - Backward-compatibility alias (deprecated, use `:reasoning_tokens`)

  **Deprecation Notice**: The `:reasoning` usage key is deprecated in favor of
  `:reasoning_tokens` and will be removed in a future version.

  ## Configuration

  Set your OpenAI API key via environment variable or application config:

      # Option 1: Environment variable (loaded from .env under Mix)
      OPENAI_API_KEY=sk-...

      # Option 2: Store in application config
      ReqLLM.put_key(:openai_api_key, "sk-...")

  ## Examples

      # Simple text generation (ChatAPI)
      model = ReqLLM.model("openai:gpt-4")
      {:ok, response} = ReqLLM.generate_text(model, "Hello!")

      # Reasoning model (ResponsesAPI)
      model = ReqLLM.model("openai:o1")
      {:ok, response} = ReqLLM.generate_text(model, "Solve this problem...")
      response.usage.reasoning_tokens  # Reasoning tokens used

      # Streaming with reasoning
      {:ok, stream} = ReqLLM.stream_text(model, "Complex question", stream: true)

      # Tool calling (both APIs)
      tools = [%ReqLLM.Tool{name: "get_weather", ...}]
      {:ok, response} = ReqLLM.generate_text(model, "What's the weather?", tools: tools)

      # Embeddings (ChatAPI)
      {:ok, embedding} = ReqLLM.generate_embedding("openai:text-embedding-3-small", "Hello world")

      # Reasoning effort (ResponsesAPI)
      {:ok, response} = ReqLLM.generate_text(
        "openai:gpt-5",
        "Hard problem",
        reasoning_effort: :high
      )

      # Image generation (ImagesAPI)
      {:ok, response} = ReqLLM.generate_image("openai:gpt-image-1", "A futuristic city at sunset")

      # DALL-E with options
      {:ok, response} = ReqLLM.generate_image(
        "openai:dall-e-3",
        "A watercolor painting of a forest",
        size: {1792, 1024},
        quality: :hd,
        style: :natural
      )
  """

  use ReqLLM.Provider,
    id: :openai,
    default_base_url: "https://api.openai.com/v1",
    default_env_key: "OPENAI_API_KEY"

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Images.OpenAICompatible
  alias ReqLLM.Provider.Options

  # The Responses API supports richer file types than the Chat Completions API.
  @responses_api_mimes ~w(image/jpeg image/png image/gif image/webp application/pdf)
  @cyber_access_programs ~w(standard daybreak_blue daybreak_red)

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

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["openai_decisions"]

  @provider_schema [
    access_token: [
      type: :string,
      doc: "OAuth access token used as Authorization Bearer credential"
    ],
    auth_mode: [
      type: {:in, [:api_key, :oauth, :none, "none"]},
      default: :api_key,
      doc: "Authentication mode: :api_key (default), :oauth, or :none"
    ],
    oauth_file: [
      type: :string,
      doc: "Path to an oauth/auth JSON file with provider credentials"
    ],
    auth_file: [
      type: :string,
      doc: "Alias for :oauth_file"
    ],
    oauth_http_options: [
      type: {:list, :any},
      doc: "HTTP options for OAuth refresh requests"
    ],
    dimensions: [
      type: :pos_integer,
      doc: "Dimensions for embedding models (e.g., text-embedding-3-small supports 512-1536)"
    ],
    encoding_format: [type: :string, doc: "Format for embedding output (float, base64)"],
    max_completion_tokens: [
      type: :integer,
      doc: "Maximum completion tokens (required for reasoning models like o1, o3, gpt-5)"
    ],
    max_output_tokens: [
      type: :integer,
      doc: "Maximum output tokens for Responses API models"
    ],
    include: [
      type: {:list, :string},
      doc:
        "Responses API include values, such as reasoning.encrypted_content for reasoning signatures"
    ],
    reasoning_summary: [
      type: {:or, [:string, {:in, [:auto, :concise, :detailed]}]},
      doc:
        "Controls whether the model returns a human-readable summary of its reasoning (auto, concise, detailed)"
    ],
    reasoning_context: [
      type: {:or, [{:in, [:current_turn, :all_turns]}, {:in, ["current_turn", "all_turns"]}]},
      doc:
        "Which earlier reasoning items the model renders into context (current_turn or all_turns). Responses API, GPT-5.4 and later."
    ],
    multi_agent: [
      type: {:or, [:map, :keyword_list]},
      doc: "Responses beta configuration: %{enabled: true, max_concurrent_subagents: 3}."
    ],
    context_management: [
      type: {:list, {:or, [{:map, {:or, [:atom, :string]}, :any}, :keyword_list]}},
      doc:
        "Responses API context_management entries, such as [%{type: \"compaction\", compact_threshold: 200_000}] for server-side compaction"
    ],
    access_programs: [
      type: {:custom, __MODULE__, :validate_access_programs, []},
      doc: "Responses API access program selection, such as %{\"cyber\" => \"daybreak_blue\"}"
    ],
    openai_structured_output_mode: [
      type: {:in, [:auto, :json_schema, :tool_strict]},
      default: :auto,
      doc: """
      Strategy for structured output generation:
      - `:auto` - Use json_schema when supported, else strict tools (default)
      - `:json_schema` - Force response_format with json_schema (requires model support)
      - `:tool_strict` - Force strict: true on function tools
      """
    ],
    openai_json_schema_strict: [
      type: :boolean,
      default: true,
      doc: """
      Whether to use strict mode for JSON schema response format.
      When `true` (default), OpenAI enforces strict schema validation which requires
      all schema properties to have explicit types and `additionalProperties: false`.
      Set to `false` when using schemas with features incompatible with strict mode
      (e.g., `additionalProperties: {}` from Ecto :map fields).
      """
    ],
    response_format: [
      type: :map,
      doc: "Response format configuration (e.g., json_schema for structured output)"
    ],
    openai_parallel_tool_calls: [
      type: {:or, [:boolean, nil]},
      default: nil,
      doc: "Override parallel_tool_calls setting. Required false for json_schema mode."
    ],
    previous_response_id: [
      type: :string,
      doc: "Previous response ID for Responses API tool resume flow"
    ],
    store: [
      type: :boolean,
      doc:
        "Whether to store responses for multi-turn chaining via previous_response_id. " <>
          "Set to false for Zero Data Retention (ZDR) organizations."
    ],
    prompt_cache_key: [
      type: :string,
      doc: "Stable key for OpenAI prompt-cache matching"
    ],
    prompt_cache_options: [
      type: {:or, [:map, :keyword_list]},
      doc:
        "OpenAI prompt-cache policy for GPT-5.6 and later models, such as %{mode: \"explicit\", ttl: \"30m\"}"
    ],
    openai_stream_transport: [
      type: {:in, [:sse, :websocket]},
      default: :sse,
      doc:
        "Streaming transport for Responses models. Use :websocket for OpenAI WebSocket mode; SSE remains the default."
    ],
    openai_reuse_websocket: [
      type: :boolean,
      default: false,
      doc:
        "Request that higher-level agent runtimes reuse one Responses API WebSocket across multiple response.create turns."
    ],
    openai_websocket_session: [
      type: :any,
      doc:
        "Existing ReqLLM.Streaming.WebSocketSession pid to reuse for Responses API streams. " <>
          "When set, ReqLLM sends the response.create event on that socket and leaves socket ownership to the caller."
    ],
    openai_compatible_backend: [
      type: {:or, [{:in, [:ollama]}, {:in, ["ollama"]}]},
      doc:
        "Explicit OpenAI-compatible backend marker. Set to :ollama to allow missing API keys for unauthenticated local deployments."
    ],
    tool_outputs: [
      type: {:list, :any},
      doc:
        "Tool execution results for Responses API tool resume flow (list of %{call_id, output})"
    ],
    service_tier: [
      type: {:or, [:atom, :string]},
      doc:
        "Service tier for request prioritization ('auto', 'default', 'flex', 'fast', 'priority', or 'ultrafast')"
    ],
    openai_max_tool_calls: [
      type: :pos_integer,
      doc: "Maximum total built-in tool calls in a Responses API request"
    ],
    verbosity: [
      type: {:or, [:atom, :string]},
      doc:
        "Constrains the verbosity of the model's response. Supported values: 'low', 'medium', 'high'. Defaults to 'medium'."
    ],
    openai_logprobs: [
      type: :boolean,
      doc: "Whether to return log probabilities of output tokens"
    ],
    openai_top_logprobs: [
      type: {:in, 0..20},
      doc:
        "Number of most likely tokens to return at each position (0–20, requires openai_logprobs: true)"
    ],
    modalities: [
      type: {:list, :string},
      doc: "Chat Completions output modalities, such as [\"text\", \"audio\"]"
    ],
    audio: [
      type: {:or, [:map, :keyword_list]},
      doc: "Chat Completions audio output options, such as voice and format"
    ],
    web_search_options: [
      # Not plain `:map` — that rejects string keys, and OpenAI's search config
      # is a JSON object (`"search_context_size"`, `"user_location"`).
      type: {:or, [{:map, {:or, [:atom, :string]}, :any}, :keyword_list]},
      doc:
        "Chat Completions web search configuration, forwarded as the `web_search_options` body field. " <>
          "Required to enable web search on `*-search-preview` models; pass `%{}` for defaults. " <>
          "The Responses API takes web search as a tool instead (`tools: [%{\"type\" => \"web_search\"}]`)."
    ],
    safety_identifier: [
      type: :string,
      doc: "Stable safety identifier for OpenAI Decisions requests, with at most 128 characters"
    ]
  ]

  @doc false
  def validate_access_programs(%{cyber: cyber} = programs)
      when map_size(programs) == 1 and cyber in @cyber_access_programs,
      do: {:ok, %{"cyber" => cyber}}

  def validate_access_programs(%{"cyber" => cyber} = programs)
      when map_size(programs) == 1 and cyber in @cyber_access_programs,
      do: {:ok, programs}

  def validate_access_programs(_programs),
    do:
      {:error,
       ~s(expected a map with only "cyber" set to "standard", "daybreak_blue", or "daybreak_red")}

  @compile {:no_warn_undefined, [{nil, :path, 0}]}

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(%LLMDB.Model{} = model, operation, _opts)
      when operation in [:chat, :object] do
    case ReqLLM.RequestPlan.openai_surface(model) do
      {:ok, :openai_responses, _api_module, _warnings} -> :openai_responses
      {:ok, :openai_chat_completions, _api_module, _warnings} -> :openai_chat
      {:error, _error} -> :provider
    end
  end

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(_model), do: :openai_effort

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, openai_reasoning: :openai_effort)

  @doc false
  @spec resolved_reasoning_advisory_rules() :: ReqLLM.Provider.Reasoning.advisory_rules()
  def resolved_reasoning_advisory_rules, do: [budget: {:effort_controls, "OpenAI"}]

  @doc false
  @spec resolved_pricing_fact_keys() :: [atom()]
  def resolved_pricing_fact_keys, do: [:service_tier]

  @doc false
  @spec resolved_pricing_metadata(term()) :: map() | nil
  def resolved_pricing_metadata(%ReqLLM.Response{provider_meta: meta}), do: meta
  def resolved_pricing_metadata(data) when is_map(data), do: data
  def resolved_pricing_metadata(_body), do: nil

  @doc false
  @spec resolved_pricing_context(String.t() | URI.t() | nil, map() | nil, term(), term()) ::
          map()
  def resolved_pricing_context(url, metadata, pricing_context, _request_body),
    do: ReqLLM.PricingContext.from_openai(url, metadata, pricing_context)

  @doc false
  @spec resolved_image_streaming?() :: true
  def resolved_image_streaming?, do: true

  @doc false
  @spec resolved_anonymous_auth?() :: true
  def resolved_anonymous_auth?, do: true

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:image, :speech, :transcription]

  @doc false
  @spec resolved_openai_surface?() :: true
  def resolved_openai_surface?, do: true

  @doc false
  @spec resolved_request_surface(term(), LLMDB.Model.t()) ::
          {:ok, :openai_responses | :openai_chat_completions, module(), [String.t()]} | :error
  def resolved_request_surface("openai_responses", _model),
    do: {:ok, :openai_responses, ReqLLM.Providers.OpenAI.ResponsesAPI, []}

  def resolved_request_surface("openai_chat", _model),
    do: {:ok, :openai_chat_completions, ReqLLM.Providers.OpenAI.ChatAPI, []}

  def resolved_request_surface(nil, model) do
    if ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(
         model.provider_model_id || model.id
       ) do
      {:ok, :openai_responses, ReqLLM.Providers.OpenAI.ResponsesAPI,
       ["Inferred OpenAI Responses because model wire metadata is absent"]}
    else
      {:ok, :openai_chat_completions, ReqLLM.Providers.OpenAI.ChatAPI,
       ["Defaulted to OpenAI Chat Completions because model wire metadata is absent"]}
    end
  end

  def resolved_request_surface(_protocol, _model), do: :error

  @doc false
  @spec resolved_model_normalization(LLMDB.Model.t()) :: {:wire_protocol, String.t()} | :none
  def resolved_model_normalization(model) do
    protocol =
      get_in(model, [Access.key(:extra, %{}), :wire, :protocol]) ||
        get_in(model, [Access.key(:extra, %{}), "wire", "protocol"])

    model_id = model.provider_model_id || model.id || model.model

    if is_nil(protocol) and ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(model_id) do
      {:wire_protocol, "openai_responses"}
    else
      :none
    end
  end

  defp responses_api?(model) do
    case ReqLLM.RequestPlan.openai_surface(model) do
      {:ok, surface, _api_module, _warnings} -> surface == :openai_responses
      {:error, error} -> raise error
    end
  end

  defp ensure_responses_model(model) do
    if responses_api?(model) do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "model: compact_context requires an OpenAI Responses API model, got #{model.provider}:#{model.id}"
       )}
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

  defp get_timeout_for_operation(:image, opts) do
    Keyword.get(
      opts,
      :receive_timeout,
      Application.get_env(:req_llm, :image_receive_timeout, 120_000)
    )
  end

  defp get_timeout_for_operation(_operation, opts) do
    user_timeout = Keyword.get(opts, :receive_timeout)
    default_timeout = Application.get_env(:req_llm, :receive_timeout, 30_000)

    user_timeout || default_timeout
  end

  defp get_timeout_for_model(api_mod, opts) do
    user_timeout = Keyword.get(opts, :receive_timeout)
    thinking_timeout = Application.get_env(:req_llm, :thinking_timeout, 300_000)

    cond do
      user_timeout != nil ->
        user_timeout

      api_mod == ReqLLM.Providers.OpenAI.ResponsesAPI ->
        thinking_timeout

      true ->
        get_timeout_for_operation(:chat, opts)
    end
  end

  @doc false
  def pre_validate_options(operation, model, opts) do
    if Keyword.has_key?(opts[:provider_options] || [], :access_programs) and
         (operation not in [:chat, :object] or not responses_api?(model)) do
      raise ReqLLM.Error.Invalid.Parameter,
        parameter: "access_programs requires an OpenAI Responses API generation request"
    end

    opts = ReqLLM.Provider.Reasoning.normalize_effort_option(opts)
    ReqLLM.Providers.OpenAI.Astra.validate_options!(model, opts)

    ReqLLM.Providers.OpenAI.MultiAgent.configuration(
      Keyword.put(opts, :operation, operation),
      model.provider_model_id || model.id
    )

    opts
  end

  @impl ReqLLM.Provider
  @doc """
  Custom prepare_request to route requests to appropriate API endpoints.

  - :image operations route to `/v1/images/generations` or `/v1/images/edits` via ImagesAPI
  - :chat operations detect model type and route to ChatAPI or ResponsesAPI
  - :object operations maintain OpenAI-specific token handling
  """
  def prepare_request(:image, model_spec, prompt_or_messages, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts),
         stream? = Keyword.get(opts, :stream, false) == true,
         :ok <- validate_image_stream(opts, stream?),
         {:ok, context, prompt} <-
           OpenAICompatible.image_context(prompt_or_messages, opts),
         :ok <- OpenAICompatible.validate_options(opts),
         process_input = prepare_options_input(opts, context, :image, stream?),
         {:ok, processed_opts} <-
           Options.process(__MODULE__, :image, model, process_input) do
      {:ok, build_image_http_request(model, context, prompt, stream?, opts, processed_opts)}
    end
  end

  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts),
         {:ok, context} <- normalize_context(prompt, opts),
         operation = Keyword.get(opts, :operation, :chat),
         stream? = Keyword.get(opts, :stream, false) == true,
         {:ok, plan} <-
           ReqLLM.RequestPlan.declared_fast_plan(model, operation, __MODULE__, context, opts),
         :ok <- validate_attachments(context, plan),
         process_input = prepare_options_input(opts, context, :chat, stream?),
         {:ok, processed_opts} <-
           Options.process(__MODULE__, :chat, model, process_input) do
      {:ok,
       build_chat_http_request(model, operation, context, stream?, plan, opts, processed_opts)}
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts) do
      compiled_schema = Keyword.fetch!(opts, :compiled_schema)

      case determine_output_mode(model, opts) do
        :json_schema ->
          prepare_json_schema_request(model, prompt, compiled_schema, opts)

        :tool_strict ->
          prepare_strict_tool_request(model, prompt, compiled_schema, opts)
      end
    end
  end

  def prepare_request(:evaluate, model_spec, %{state: state, questions: questions}, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts),
         :ok <- reject_evaluate_streaming(opts),
         {:ok, endpoint} <- ReqLLM.Evaluation.Execution.endpoint(model, base_url(), opts),
         execution = model.execution.evaluate,
         safety_identifier = decisions_safety_identifier(opts),
         {:ok, body, contract} <-
           ReqLLM.Providers.OpenAI.DecisionsAPI.compile_request(
             execution.provider_model_id,
             state,
             questions,
             safety_identifier
           ) do
      {:ok, build_evaluate_http_request(model, endpoint, execution, body, contract, opts)}
    end
  end

  def prepare_request(:transcription, model_spec, audio_data, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts) do
      {:ok, build_transcription_http_request(model, audio_data, opts)}
    end
  end

  def prepare_request(:compact, model_spec, context, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts),
         :ok <- ensure_responses_model(model),
         {:ok, context} <- normalize_context(context, opts),
         opts_with_context =
           opts |> Keyword.put(:context, context) |> Keyword.put(:operation, :compact),
         {:ok, processed_opts} <-
           Options.process(__MODULE__, :compact, model, opts_with_context) do
      {:ok, build_compact_http_request(model, context, opts, processed_opts)}
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    case ReqLLM.Provider.Defaults.prepare_request(
           __MODULE__,
           operation,
           model_spec,
           input,
           opts
         ) do
      {:error, %Parameter{parameter: param}} ->
        custom_param = String.replace(param, inspect(__MODULE__), "OpenAI provider")
        {:error, Parameter.exception(parameter: custom_param)}

      result ->
        result
    end
  end

  defp prepare_json_schema_request(model_spec, prompt, compiled_schema, opts) do
    opts_with_format = json_schema_object_opts(model_spec, compiled_schema, opts)
    prepare_request(:chat, model_spec, prompt, opts_with_format)
  end

  @doc false
  def json_schema_object_opts(
        model_spec,
        compiled_schema,
        opts,
        max_tokens_opts \\ [fallback: 4096]
      ) do
    schema_name = Map.get(compiled_schema, :name, "output_schema")
    json_schema = ReqLLM.Schema.to_json(compiled_schema.schema)

    provider_opts = Keyword.get(opts, :provider_options, [])
    strict = Keyword.get(provider_opts, :openai_json_schema_strict, true)

    json_schema =
      if strict do
        enforce_strict_schema_requirements(json_schema)
      else
        json_schema
      end

    response_format = %{
      type: "json_schema",
      json_schema: %{
        name: schema_name,
        strict: strict,
        schema: json_schema
      }
    }

    opts
    |> Keyword.update(
      :provider_options,
      [response_format: response_format, openai_parallel_tool_calls: false],
      fn existing_provider_opts ->
        existing_provider_opts
        |> Keyword.put(:response_format, response_format)
        |> Keyword.put(:openai_parallel_tool_calls, false)
      end
    )
    |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, max_tokens_opts)
    |> Keyword.put(:operation, :object)
  end

  @dialyzer {:nowarn_function, prepare_strict_tool_request: 4}
  defp prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts) do
    opts_with_tool = strict_tool_object_opts(model_spec, compiled_schema, opts)
    prepare_request(:chat, model_spec, prompt, opts_with_tool)
  end

  @doc false
  @dialyzer {:nowarn_function, strict_tool_object_opts: 4}
  def strict_tool_object_opts(
        model_spec,
        compiled_schema,
        opts,
        max_tokens_opts \\ [fallback: 4096]
      ) do
    structured_output_tool =
      ReqLLM.Tool.new!(
        name: "structured_output",
        description: "Generate structured output matching the provided schema",
        parameter_schema: compiled_schema.schema,
        strict: true,
        callback: fn _args -> {:ok, "structured output generated"} end
      )

    opts
    |> Keyword.update(:tools, [structured_output_tool], &[structured_output_tool | &1])
    |> Keyword.put(:tool_choice, %{
      type: "function",
      function: %{name: "structured_output"}
    })
    |> Keyword.update(
      :provider_options,
      [],
      &Keyword.put(&1, :openai_parallel_tool_calls, false)
    )
    |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, max_tokens_opts)
    |> Keyword.put(:operation, :object)
  end

  @doc """
  Translates provider-specific options for different model types.

  Uses a profile-based system to apply model-specific parameter transformations.
  Profiles are resolved from model metadata and capabilities, making it easy to
  add new model-specific rules without modifying this function.

  ## Reasoning Models

  Models with reasoning capabilities (o1, o3, o4, gpt-5, etc.) have special parameter requirements:
  - `max_tokens` is renamed to `max_completion_tokens`
  - `temperature` may be unsupported or restricted depending on the specific model

  ## Returns

  `{translated_opts, warnings}` where warnings is a list of transformation messages.
  """
  @impl ReqLLM.Provider
  def translate_options(:image, %LLMDB.Model{} = model, opts) do
    ReqLLM.Images.OpenAICompatible.translate_options(opts, model.provider_model_id || model.id)
  end

  def translate_options(op, %LLMDB.Model{} = model, opts) do
    steps = ReqLLM.Providers.OpenAI.ParamProfiles.steps_for(op, model, opts)
    {opts1, warns} = apply_param_steps(opts, steps)

    if responses_api?(model) do
      mct = Keyword.get(opts1, :max_completion_tokens)

      if is_integer(mct) and mct < 16 do
        {Keyword.put(opts1, :max_completion_tokens, 16),
         ["Raised :max_completion_tokens to API minimum (16)" | warns]}
      else
        {opts1, warns}
      end
    else
      {opts1, warns}
    end
  end

  def translate_options(_operation, _model, opts) do
    {opts, []}
  end

  defp apply_param_steps(opts, steps) do
    Enum.reduce(steps, {opts, []}, fn step, acc -> apply_param_step(acc, step) end)
  end

  defp apply_param_step({opts, warns}, {:drop, key, msg}) do
    if Keyword.has_key?(opts, key) do
      {Keyword.delete(opts, key), maybe_param_warn(warns, msg)}
    else
      {opts, warns}
    end
  end

  defp apply_param_step({opts, warns}, {:rename, from, to, msg}) do
    case Keyword.pop(opts, from) do
      {nil, _opts} -> {opts, warns}
      {val, rest} -> {Keyword.put_new(rest, to, val), maybe_param_warn(warns, msg)}
    end
  end

  defp apply_param_step({opts, warns}, {:set_default, key, val, msg}) do
    if Keyword.has_key?(opts, key) do
      {opts, warns}
    else
      {Keyword.put(opts, key, val), maybe_param_warn(warns, msg)}
    end
  end

  defp apply_param_step({opts, warns}, {:enforce_constant, key, val, on_mismatch, msg}) do
    case Keyword.fetch(opts, key) do
      :error ->
        {opts, warns}

      {:ok, ^val} ->
        {opts, warns}

      {:ok, _other} ->
        case on_mismatch do
          :drop -> {Keyword.delete(opts, key), maybe_param_warn(warns, msg)}
          :fix -> {Keyword.put(opts, key, val), maybe_param_warn(warns, msg)}
          :error -> {opts, [msg | warns]}
        end
    end
  end

  defp apply_param_step({opts, warns}, {:validate, key, fun, msg}) do
    case Keyword.fetch(opts, key) do
      :error -> {opts, warns}
      {:ok, val} -> if(fun.(val), do: {opts, warns}, else: {opts, [msg | warns]})
    end
  end

  defp apply_param_step({opts, warns}, {:transform, key, fun, msg}) do
    case Keyword.fetch(opts, key) do
      :error -> {opts, warns}
      {:ok, val} -> {Keyword.put(opts, key, fun.(val)), maybe_param_warn(warns, msg)}
    end
  end

  defp maybe_param_warn(warns, nil), do: warns
  defp maybe_param_warn(warns, msg), do: [msg | warns]

  @impl ReqLLM.Provider
  def oauth_provider_id, do: "openai-codex"

  @impl ReqLLM.Provider
  def refresh_oauth_credentials(credentials, opts) do
    ReqLLM.Providers.OpenAI.OAuth.refresh(credentials, opts)
  end

  def attach_websocket_stream(model, context, opts) do
    operation = opts[:operation] || :chat
    plan_opts = opts |> Keyword.put(:stream, true) |> Keyword.put(:stream_transport, :websocket)

    case plan_declared_websocket_request(model, operation, context, plan_opts) do
      {:ok, plan} ->
        if function_exported?(plan.api_module, :attach_websocket_stream, 3) do
          case Function.capture(plan.api_module, :attach_websocket_stream, 3).(
                 model,
                 context,
                 opts
               ) do
            {:ok, config} -> {:ok, Map.put(config, :request_plan, request_plan_metadata(plan))}
            result -> result
          end
        else
          websocket_surface_error(model, plan.api_module)
        end

      {:error, %ReqLLM.Error.Invalid.Parameter{} = error} ->
        websocket_planning_error(model, error)

      {:error, error} ->
        {:error, error}
    end
  end

  defp plan_declared_websocket_request(model, operation, context, plan_opts) do
    with {:ok, resolved_model} <- resolve_model(model) do
      plan_declared_request(resolved_model, operation, context, plan_opts)
    end
  end

  defp resolve_model(%LLMDB.Model{provider: :openai, id: id} = model)
       when is_binary(id) and id != "" do
    case resolved_model_normalization(model) do
      :none -> {:ok, model}
      {:wire_protocol, _} -> ReqLLM.model(model)
    end
  end

  defp resolve_model(%LLMDB.Model{provider: provider, id: id} = model)
       when is_atom(provider) and not is_nil(provider) and is_binary(id) and id != "" do
    {:ok, model}
  end

  defp resolve_model(model_spec), do: ReqLLM.model(model_spec)

  defp normalize_context(%ReqLLM.Context{} = context, opts) do
    if context_needs_normalization?(context, opts) do
      ReqLLM.Context.normalize(context, opts)
    else
      {:ok, context}
    end
  end

  defp normalize_context(prompt, opts), do: ReqLLM.Context.normalize(prompt, opts)

  defp context_needs_normalization?(%ReqLLM.Context{} = context, opts) do
    needs_system? =
      is_binary(Keyword.get(opts, :system_prompt)) and
        not Enum.any?(context.messages, &(&1.role == :system))

    opts_tools = Keyword.get(opts, :tools)
    needs_tools? = is_list(opts_tools) and opts_tools != [] and context.tools != opts_tools

    needs_system? or needs_tools?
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

  defp websocket_surface_error(model, api_module) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason:
         "OpenAI WebSocket mode is only supported for Responses models. #{LLMDB.Model.spec(model)} routes to #{inspect(api_module)}."
     )}
  end

  defp websocket_planning_error(model, error) do
    case ReqLLM.RequestPlan.openai_surface(model) do
      {:ok, :openai_chat_completions, api_module, _warnings} ->
        websocket_surface_error(model, api_module)

      _result ->
        {:error, ReqLLM.Error.API.Request.exception(reason: error.parameter)}
    end
  end

  def start_responses_session(%LLMDB.Model{} = model, opts \\ []) do
    ReqLLM.Providers.OpenAI.WebSocket.start_responses_session(model, opts)
  end

  @impl ReqLLM.Provider
  def stream_transport(_model, opts) do
    provider_opts = Keyword.get(opts, :provider_options, [])
    session = Keyword.get(provider_opts, :openai_websocket_session)

    case Keyword.get(provider_opts, :openai_stream_transport, :sse) do
      transport when transport in [:websocket, "websocket"] ->
        if websocket_session_fell_back?(session), do: :http, else: :websocket

      _ ->
        :http
    end
  end

  defp websocket_session_fell_back?(session) when is_pid(session) do
    ReqLLM.Streaming.WebSocketSession.http_fallback?(session)
  catch
    :exit, _reason -> false
  end

  defp websocket_session_fell_back?(_session), do: false

  @doc false
  def resolve_request_credential!(%LLMDB.Model{} = model, opts) do
    case ReqLLM.Auth.resolve(model, opts) do
      {:ok, credential} ->
        credential

      {:error, message} ->
        if allow_missing_api_key?(model, opts) and missing_api_key_error?(message) do
          :none
        else
          raise ReqLLM.Error.Invalid.Parameter.exception(parameter: message)
        end
    end
  end

  @doc false
  def auth_header_list(:none), do: []
  def auth_header_list(credential), do: [{"authorization", "Bearer " <> credential.token}]

  @doc """
  Custom body building that delegates to the selected OpenAI API driver.
  """
  @impl ReqLLM.Provider
  def build_body(operation, %LLMDB.Model{} = model, input, opts) do
    api_mod =
      Keyword.get(opts, :api_mod) ||
        case ReqLLM.RequestPlan.openai_surface(model) do
          {:ok, _surface, resolved_api_mod, _warnings} -> resolved_api_mod
          {:error, _reason} -> ReqLLM.Providers.OpenAI.ChatAPI
        end

    api_mod.build_body(operation, model, input, opts)
  end

  @doc """
  Custom `decode_response/2` delegating to the selected OpenAI API driver.

  Auto-detects the API type from the response body if not already set.
  """
  @impl ReqLLM.Provider
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    api_mod =
      Request.get_private(req, :api_mod) ||
        Request.get_option(req, :api_mod) ||
        detect_api_from_response(resp)

    case api_mod.decode_response(req, resp) do
      {:ok, %ReqLLM.Response{} = response} ->
        {:ok, stamp_api_type_on_response(response, api_type_for_mod(api_mod))}

      other ->
        other
    end
  end

  defp detect_api_from_response(resp) do
    body = ReqLLM.Provider.Utils.ensure_parsed_body(resp.body)

    case body do
      %{"object" => "response"} -> ReqLLM.Providers.OpenAI.ResponsesAPI
      %{"object" => "chat.completion"} -> ReqLLM.Providers.OpenAI.ChatAPI
      %{"answers" => _answers} -> ReqLLM.Providers.OpenAI.DecisionsAPI
      %ReqLLM.Response{} -> ReqLLM.Providers.OpenAI.ChatAPI
      _ -> ReqLLM.Providers.OpenAI.ChatAPI
    end
  rescue
    _ -> ReqLLM.Providers.OpenAI.ChatAPI
  end

  # Surfaces the OpenAI API surface to the OTel bridge as
  # `openai.api.type` (chat_completions / responses / embeddings). Stamping
  # at the dispatcher is cheap and avoids brittle URL-path inference.
  defp api_type_for_mod(ReqLLM.Providers.OpenAI.ResponsesAPI), do: "responses"
  defp api_type_for_mod(ReqLLM.Providers.OpenAI.ChatAPI), do: "chat_completions"
  defp api_type_for_mod(ReqLLM.Providers.OpenAI.DecisionsAPI), do: "decisions"
  defp api_type_for_mod(_), do: nil

  defp decisions_safety_identifier(opts) do
    case Keyword.get(opts, :provider_options, []) do
      provider_options when is_list(provider_options) ->
        Keyword.get(provider_options, :safety_identifier)

      provider_options when is_map(provider_options) ->
        Map.get(provider_options, :safety_identifier) ||
          Map.get(provider_options, "safety_identifier")

      _provider_options ->
        nil
    end
  end

  defp stamp_api_type_on_response(resp, nil), do: resp

  defp stamp_api_type_on_response(%ReqLLM.Response{provider_meta: meta} = resp, type) do
    meta = meta || %{}

    if has_api_type?(meta) do
      resp
    else
      %{resp | provider_meta: Map.put(meta, "api_type", type)}
    end
  end

  defp has_api_type?(meta) when is_map(meta),
    do: Map.has_key?(meta, "api_type") or Map.has_key?(meta, :api_type)

  defp has_api_type?(_), do: false

  @doc """
  Custom decode_stream_event to route based on model API type.
  """
  @impl ReqLLM.Provider
  def decode_stream_event(event, model) do
    {chunks, _state} = decode_stream_event(event, model, nil)
    chunks
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, state) do
    cond do
      ReqLLM.Images.OpenAICompatible.gpt_image_model?(model) ->
        {ReqLLM.Images.OpenAICompatible.decode_stream_event(event, model), state}

      responses_api?(model) ->
        ReqLLM.Providers.OpenAI.ResponsesAPI.decode_stream_event(event, model, state)

      true ->
        chunks = ReqLLM.Providers.OpenAI.ChatAPI.decode_stream_event(event, model)
        {chunks, state}
    end
  end

  @doc false
  def supports_json_schema?(%LLMDB.Model{} = model) do
    ReqLLM.ModelHelpers.json_schema?(model)
  end

  @doc false
  def supports_strict_tools?(%LLMDB.Model{} = model) do
    ReqLLM.ModelHelpers.tools_strict?(model)
  end

  @doc false
  def has_other_tools?(opts) do
    tools = Keyword.get(opts, :tools, [])
    Enum.any?(tools, fn tool -> tool.name != "structured_output" end)
  end

  @doc false
  def determine_output_mode(model, opts) do
    explicit_mode = Keyword.get(opts, :openai_structured_output_mode, :auto)

    case explicit_mode do
      :auto ->
        cond do
          supports_json_schema?(model) and not has_other_tools?(opts) -> :json_schema
          supports_strict_tools?(model) -> :tool_strict
          true -> :tool_strict
        end

      mode ->
        mode
    end
  end

  defp enforce_strict_schema_requirements(schema) do
    ReqLLM.Providers.OpenAI.AdapterHelpers.enforce_strict_recursive(schema)
  end

  defp validate_attachments(context, plan) do
    case plan.api_module do
      ReqLLM.Providers.OpenAI.ResponsesAPI ->
        validate_responses_api_attachments(context)

      _ ->
        case ReqLLM.Provider.Defaults.validate_image_only_attachments(context) do
          :ok ->
            :ok

          {:error, message} ->
            {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}
        end
    end
  end

  defp validate_responses_api_attachments(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

    unsupported =
      messages
      |> Enum.flat_map(fn msg -> msg.content || [] end)
      |> Enum.filter(fn part ->
        part.type == :file and part.media_type not in @responses_api_mimes
      end)

    case unsupported do
      [] ->
        :ok

      parts ->
        mimes = parts |> Enum.map(& &1.media_type) |> Enum.uniq() |> Enum.join(", ")

        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "OpenAI Responses API supports image and PDF attachments. " <>
               "Found unsupported file types: #{mimes}."
         )}
    end
  end

  defp transcription_response_format(%LLMDB.Model{id: model_id}) do
    cond do
      String.starts_with?(model_id, "gpt-4o-transcribe") -> "json"
      String.starts_with?(model_id, "gpt-4o-mini-transcribe") -> "json"
      true -> "verbose_json"
    end
  end

  defp maybe_add_transcription_part(parts, _key, nil), do: parts
  defp maybe_add_transcription_part(parts, key, value), do: parts ++ [{key, to_string(value)}]

  defp build_image_http_request(model, context, prompt, stream?, raw_opts, processed_opts) do
    api_mod = ReqLLM.Providers.OpenAI.ImagesAPI
    image_edit? = not stream? and OpenAICompatible.image_edit?(processed_opts)
    path = if image_edit?, do: api_mod.path(:edit), else: api_mod.path()
    model_id = model.provider_model_id || model.id
    effective_base_url = Keyword.get(processed_opts, :base_url, base_url())

    image_keys =
      (supported_provider_options() ++ OpenAICompatible.request_option_keys()) |> Enum.uniq()

    image_opts =
      processed_opts
      |> Keyword.take(image_keys)
      |> Keyword.merge(
        operation: :image,
        model: model_id,
        prompt: prompt,
        context: context,
        base_url: effective_base_url,
        api_mod: api_mod,
        stream: stream?
      )

    {payload_opts, content_headers} =
      if image_edit? do
        multipart = OpenAICompatible.edit_image_form_multipart(image_opts)
        {%{form_multipart: multipart}, []}
      else
        body = api_mod.build_body(:image, model, context, image_opts)
        {%{json: body}, [{"content-type", "application/json"}]}
      end

    extra_options =
      %{
        operation: :image,
        model: model_id,
        prompt: prompt,
        context: context,
        api_mod: api_mod,
        stream: stream?
      }
      |> maybe_put_image_field(:output_format, processed_opts[:output_format])
      |> maybe_put_image_field(:size, processed_opts[:size])
      |> maybe_put_image_field(:quality, processed_opts[:quality])
      |> Map.merge(payload_opts)

    build_openai_http_request(
      model: model,
      operation: :image,
      url: path,
      base_url: effective_base_url,
      opts: processed_opts,
      transport_opts: Keyword.merge(raw_opts, processed_opts),
      timeout: get_timeout_for_operation(:image, processed_opts),
      content_headers: content_headers,
      stream?: stream?,
      extra_options: extra_options,
      extra_private: %{
        context: context,
        stream: stream?,
        api_mod: api_mod,
        output_format: processed_opts[:output_format],
        size: processed_opts[:size],
        quality: processed_opts[:quality]
      }
    )
  end

  defp build_chat_http_request(
         model,
         operation,
         context,
         stream?,
         plan,
         raw_opts,
         processed_opts
       ) do
    api_mod = plan.api_module
    path = Function.capture(api_mod, :path, 0).()
    model_id = model.provider_model_id || model.id

    body_opts =
      processed_opts
      |> Keyword.put(:stream, stream?)
      |> Keyword.put(:operation, operation)

    body = api_mod.build_body(operation, model, context, body_opts)

    request =
      build_openai_http_request(
        model: model,
        operation: operation,
        url: path,
        opts: processed_opts,
        transport_opts: Keyword.merge(raw_opts, processed_opts),
        timeout: get_timeout_for_model(api_mod, processed_opts),
        content_headers: [{"content-type", "application/json"}],
        stream?: stream?,
        extra_options: %{
          json: body,
          operation: operation,
          model: model_id,
          api_mod: api_mod,
          stream: stream?
        },
        extra_private: %{
          context: context,
          stream: stream?,
          api_mod: api_mod,
          compiled_schema: Keyword.get(processed_opts, :compiled_schema),
          req_llm_request_plan: request_plan_metadata(plan)
        }
      )

    if api_mod == ReqLLM.Providers.OpenAI.ResponsesAPI do
      ReqLLM.Providers.OpenAI.MultiAgent.put_http_header(request, body["model"])
    else
      request
    end
  end

  defp build_evaluate_http_request(model, endpoint, execution, body, contract, opts) do
    api_mod = ReqLLM.Providers.OpenAI.DecisionsAPI

    extra_private =
      %{api_mod: api_mod, req_llm_evaluation_provider: model.provider}
      |> Map.put(api_mod.request_private_key(), contract)

    build_openai_http_request(
      model: model,
      operation: :evaluate,
      base_url: endpoint.base_url,
      url: ReqLLM.Evaluation.Execution.url(endpoint.base_url, endpoint.path),
      opts: opts,
      transport_opts: opts,
      timeout: get_timeout_for_operation(:evaluate, opts),
      content_headers: [{"content-type", "application/json"}],
      extra_options: %{
        json: body,
        decisions_body: body,
        operation: :evaluate,
        model: execution.provider_model_id,
        api_mod: api_mod
      },
      extra_private: extra_private,
      telemetry_original_opts: Keyword.get(opts, :telemetry_original_opts, opts)
    )
  end

  defp build_transcription_http_request(model, audio_data, opts) do
    media_type = Keyword.get(opts, :media_type, "audio/mpeg")
    language = Keyword.get(opts, :language)
    provider_options = Keyword.get(opts, :provider_options, [])

    ext = ReqLLM.Provider.Defaults.media_type_to_extension(media_type)
    filename = "audio.#{ext}"
    response_format = transcription_response_format(model)

    form_parts =
      [
        file: {audio_data, filename: filename, content_type: media_type},
        model: model.id,
        response_format: response_format
      ]
      |> maybe_add_transcription_part(:language, language)
      |> maybe_add_transcription_provider_parts(provider_options)

    telemetry_opts =
      opts
      |> Keyword.put(:operation, :transcription)
      |> Keyword.put(:audio_bytes, audio_bytes_size(audio_data))
      |> Keyword.put(:media_type, media_type)

    build_openai_http_request(
      model: model,
      operation: :transcription,
      url: "/audio/transcriptions",
      opts: opts,
      transport_opts: opts,
      timeout: Keyword.get(opts, :receive_timeout, 120_000),
      content_headers: [],
      extra_options: %{
        form_multipart: form_parts,
        operation: :transcription,
        model: model.provider_model_id || model.id
      },
      telemetry_original_opts: telemetry_opts
    )
  end

  defp build_compact_http_request(model, context, raw_opts, processed_opts) do
    api_mod = ReqLLM.Providers.OpenAI.ResponsesAPI
    model_id = model.provider_model_id || model.id

    body =
      api_mod.build_body(
        :compact,
        model,
        context,
        Keyword.put(processed_opts, :operation, :compact)
      )

    build_openai_http_request(
      model: model,
      operation: :compact,
      url: api_mod.compact_path(),
      opts: processed_opts,
      transport_opts: Keyword.merge(raw_opts, processed_opts),
      timeout: get_timeout_for_model(api_mod, processed_opts),
      content_headers: [{"content-type", "application/json"}],
      extra_options: %{
        json: body,
        operation: :compact,
        model: model_id,
        api_mod: api_mod
      },
      extra_private: %{context: context, api_mod: api_mod}
    )
  end

  defp build_openai_http_request(spec) do
    model = Keyword.fetch!(spec, :model)
    operation = Keyword.fetch!(spec, :operation)
    opts = Keyword.fetch!(spec, :opts)
    transport_opts = Keyword.get(spec, :transport_opts, opts)
    timeout = Keyword.fetch!(spec, :timeout)
    stream? = Keyword.get(spec, :stream?, false)
    content_headers = Keyword.get(spec, :content_headers, [])
    http_options = extract_http_options(opts)
    credential = resolve_request_credential!(model, opts)
    effective_base_url = Keyword.get(spec, :base_url) || Keyword.get(opts, :base_url, base_url())

    headers =
      content_headers
      |> Kernel.++(auth_header_list(credential))
      |> maybe_append_accept_sse(stream?)
      |> Kernel.++(extract_custom_headers(http_options))

    request_options =
      transport_opts
      |> build_transport_options(http_options, timeout)
      |> Map.merge(Keyword.get(spec, :extra_options, %{}))

    telemetry_original_opts =
      Keyword.get_lazy(spec, :telemetry_original_opts, fn ->
        Keyword.get(opts, :telemetry_original_opts)
      end)

    private =
      %{
        model: model,
        req_llm_model: model,
        operation: operation,
        options: opts,
        provider_mod: __MODULE__,
        telemetry_original_opts: telemetry_original_opts,
        req_llm_pricing_context: Keyword.get(opts, :pricing_context),
        fixture: Keyword.get(opts, :fixture)
      }
      |> Map.merge(Keyword.get(spec, :extra_private, %{}))

    on_finch =
      Keyword.get(opts, :on_finch_request) || Map.get(http_options, :on_finch_request)

    Request.new(
      method: :post,
      base_url: effective_base_url,
      url: Keyword.fetch!(spec, :url),
      headers: headers,
      before_attempt: Map.get(http_options, :before_attempt),
      on_finch_request: on_finch,
      post_decode: Map.get(http_options, :post_decode),
      options: request_options,
      private: private
    )
  end

  defp prepare_options_input(opts, context, operation, true) do
    opts
    |> Options.strip_stream_request_options()
    |> Keyword.merge(context: context, operation: operation, stream: true)
  end

  defp prepare_options_input(opts, context, _operation, false) do
    Keyword.put(opts, :context, context)
  end

  @doc false
  def validate_http_options(opts) when is_list(opts) do
    if Keyword.has_key?(opts, :req_http_options) do
      {:error,
       Parameter.exception(
         parameter: ":req_http_options was removed in ReqLLM 2.0; pass :http_options instead"
       )}
    else
      :ok
    end
  end

  def validate_http_options(_opts), do: :ok

  defp validate_provider(%LLMDB.Model{provider: :openai}), do: :ok

  defp validate_provider(%LLMDB.Model{provider: provider}),
    do: {:error, InvalidProvider.exception(provider: provider)}

  defp validate_image_stream(_opts, false), do: :ok
  defp validate_image_stream(opts, true), do: OpenAICompatible.validate_stream_options(opts)

  defp reject_evaluate_streaming(opts) do
    if Keyword.get(opts, :stream, false) == true do
      {:error,
       Parameter.exception(
         parameter: "streaming is not supported by OpenAI Decisions; use evaluate/4"
       )}
    else
      :ok
    end
  end

  defp extract_http_options(opts) do
    case Keyword.get(opts, :http_options, []) do
      value when is_map(value) -> value
      value when is_list(value) -> Map.new(value)
      _other -> %{}
    end
  end

  defp build_transport_options(opts, http_options, default_timeout) do
    top_level = opts |> Keyword.take(@transport_option_keys) |> Map.new()
    cleaned_http = Map.drop(http_options, [:headers | @hook_keys])

    %{receive_timeout: default_timeout}
    |> Map.merge(top_level)
    |> Map.merge(cleaned_http)
  end

  defp maybe_append_accept_sse(headers, false), do: headers
  defp maybe_append_accept_sse(headers, true), do: headers ++ [{"accept", "text/event-stream"}]

  defp maybe_put_image_field(map, _key, nil), do: map
  defp maybe_put_image_field(map, key, value), do: Map.put(map, key, value)

  defp audio_bytes_size(audio_data) when is_binary(audio_data), do: byte_size(audio_data)
  defp audio_bytes_size(_audio_data), do: 0

  defp allow_missing_api_key?(%LLMDB.Model{} = model, opts) do
    auth_mode(opts) == :api_key and openai_compatible_backend(model, opts) == :ollama
  end

  defp auth_mode(opts) do
    case option_value(opts, :auth_mode) || provider_option_value(opts, :auth_mode) || :api_key do
      mode when mode in [:none, "none"] -> :none
      mode when mode in [:oauth, "oauth"] -> :oauth
      _mode -> :api_key
    end
  end

  defp openai_compatible_backend(%LLMDB.Model{extra: extra}, opts) do
    normalize_backend(
      provider_option_value(opts, :openai_compatible_backend) ||
        map_option_value(extra, :openai_compatible_backend)
    )
  end

  defp normalize_backend(:ollama), do: :ollama
  defp normalize_backend("ollama"), do: :ollama
  defp normalize_backend(_), do: nil

  defp missing_api_key_error?(message) when is_binary(message) do
    String.contains?(
      message,
      ":api_key option, config :req_llm, openai_api_key, or OPENAI_API_KEY env var"
    )
  end

  defp option_value(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp option_value(opts, key) when is_map(opts), do: map_option_value(opts, key)

  defp provider_option_value(opts, key) do
    opts
    |> option_value(:provider_options)
    |> map_or_keyword_value(key)
  end

  defp map_option_value(opts, key) when is_map(opts) do
    Map.get(opts, key) || Map.get(opts, Atom.to_string(key))
  end

  defp map_option_value(_opts, _key), do: nil

  defp map_or_keyword_value(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp map_or_keyword_value(opts, key) when is_map(opts), do: map_option_value(opts, key)
  defp map_or_keyword_value(_opts, _key), do: nil

  defp maybe_add_transcription_provider_parts(parts, opts) when is_list(opts) do
    Enum.reduce(opts, parts, fn
      {_key, nil}, acc ->
        acc

      {:timestamp_granularities, values}, acc when is_list(values) ->
        Enum.reduce(values, acc, fn v, inner_acc ->
          inner_acc ++ [{:"timestamp_granularities[]", to_string(v)}]
        end)

      {key, value}, acc ->
        acc ++ [{key, to_string(value)}]
    end)
  end

  defp maybe_add_transcription_provider_parts(parts, opts) when is_map(opts) do
    maybe_add_transcription_provider_parts(parts, Map.to_list(opts))
  end

  defp maybe_add_transcription_provider_parts(parts, _), do: parts
end

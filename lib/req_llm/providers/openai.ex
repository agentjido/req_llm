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

  # The Responses API supports richer file types than the Chat Completions API.
  @responses_api_mimes ~w(image/jpeg image/png image/gif image/webp application/pdf)
  @cyber_access_programs ~w(standard daybreak_blue daybreak_red)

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
      doc: "Req options for OAuth refresh HTTP requests"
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

  @compile {:no_warn_undefined, [{nil, :path, 0}, {nil, :attach_stream, 4}]}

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
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context, prompt} <-
           ReqLLM.Images.OpenAICompatible.image_context(prompt_or_messages, opts),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_options(opts),
         opts_with_context = Keyword.put(opts, :context, context),
         http_opts = Keyword.get(opts, :req_http_options, []),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :image, model, opts_with_context) do
      api_mod = ReqLLM.Providers.OpenAI.ImagesAPI
      image_edit? = ReqLLM.Images.OpenAICompatible.image_edit?(processed_opts)
      path = if image_edit?, do: api_mod.path(:edit), else: api_mod.path()

      req_keys =
        (supported_provider_options() ++
           [
             :context,
             :operation,
             :model,
             :provider_options,
             :req_http_options,
             :api_mod,
             :base_url
           ] ++
           ReqLLM.Images.OpenAICompatible.request_option_keys())
        |> Enum.uniq()

      timeout = get_timeout_for_operation(:image, processed_opts)
      model_id = model.provider_model_id || model.id

      image_options =
        Keyword.take(processed_opts, req_keys) ++
          [
            operation: :image,
            model: model_id,
            prompt: prompt,
            context: context,
            base_url: Keyword.get(processed_opts, :base_url, base_url()),
            api_mod: api_mod
          ]

      form_multipart_options =
        if image_edit? do
          [
            form_multipart:
              ReqLLM.Images.OpenAICompatible.edit_image_form_multipart(image_options)
          ]
        else
          []
        end

      request =
        Req.new(
          [
            url: path,
            method: :post,
            receive_timeout: timeout
          ] ++
            form_multipart_options ++
            ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(image_options)
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         operation = Keyword.get(opts, :operation, :chat),
         {:ok, plan} <- plan_declared_request(model, operation, context, opts),
         :ok <- validate_attachments(context, plan),
         opts_with_context = Keyword.put(opts, :context, context),
         http_opts = Keyword.get(opts, :req_http_options, []),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :chat, model, opts_with_context) do
      api_mod = plan.api_module
      path = Function.capture(api_mod, :path, 0).()

      req_keys =
        supported_provider_options() ++
          [
            :context,
            :operation,
            :text,
            :stream,
            :model,
            :provider_options,
            :stream_transport,
            :defer_http_events_until_telemetry?,
            :api_mod,
            :max_completion_tokens,
            :reasoning_effort,
            :service_tier
          ]

      timeout = get_timeout_for_model(api_mod, processed_opts)

      request =
        Req.new(
          [
            url: path,
            method: :post,
            receive_timeout: timeout
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: Keyword.get(processed_opts, :base_url, base_url()),
              api_mod: api_mod
            ]
        )
        |> attach(model, processed_opts)
        |> Req.Request.put_private(:req_llm_request_plan, request_plan_metadata(plan))

      {:ok, request}
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)
    {:ok, model} = ReqLLM.model(model_spec)

    mode = determine_output_mode(model, opts)

    case mode do
      :json_schema ->
        prepare_json_schema_request(model_spec, prompt, compiled_schema, opts)

      :tool_strict ->
        prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts)
    end
  end

  def prepare_request(:evaluate, model_spec, %{state: state, questions: questions}, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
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
      api_mod = ReqLLM.Providers.OpenAI.DecisionsAPI
      timeout = get_timeout_for_operation(:evaluate, opts)
      http_opts = Keyword.get(opts, :req_http_options, [])

      req_keys =
        supported_provider_options() ++
          [
            :operation,
            :model,
            :provider_options,
            :api_mod,
            :decisions_body,
            :evaluate_path,
            :base_url
          ]

      request =
        Req.new(
          [
            url: ReqLLM.Evaluation.Execution.url(endpoint.base_url, endpoint.path),
            method: :post,
            receive_timeout: timeout
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(opts, req_keys) ++
            [
              operation: :evaluate,
              model: execution.provider_model_id,
              base_url: endpoint.base_url,
              api_mod: api_mod,
              decisions_body: body
            ]
        )
        |> Req.Request.put_private(api_mod.request_private_key(), contract)
        |> attach(model, opts)

      {:ok, request}
    end
  end

  def prepare_request(:transcription, model_spec, audio_data, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      http_opts = Keyword.get(opts, :req_http_options, [])
      media_type = Keyword.get(opts, :media_type, "audio/mpeg")
      language = Keyword.get(opts, :language)
      provider_options = Keyword.get(opts, :provider_options, [])
      timeout = Keyword.get(opts, :receive_timeout, 120_000)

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

      credential = resolve_request_credential!(model, opts)

      request =
        Req.new(
          [
            url: "/audio/transcriptions",
            method: :post,
            base_url: Keyword.get(opts, :base_url, base_url()),
            receive_timeout: timeout,
            form_multipart: form_parts
          ] ++
            auth_req_options(credential) ++
            ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> maybe_put_authorization_header(credential)
        |> ReqLLM.Step.Retry.attach(opts)
        |> ReqLLM.Step.Error.attach()
        |> ReqLLM.Step.Telemetry.attach(
          model,
          opts
          |> Keyword.put(:operation, :transcription)
          |> Keyword.put(:audio_bytes, byte_size(audio_data))
          |> Keyword.put(:media_type, media_type)
        )
        |> ReqLLM.Step.Fixture.maybe_attach(model, opts)

      {:ok, request}
    end
  end

  def prepare_request(:compact, model_spec, context, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- ensure_responses_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(context, opts),
         opts_with_context =
           opts |> Keyword.put(:context, context) |> Keyword.put(:operation, :compact),
         http_opts = Keyword.get(opts, :req_http_options, []),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :compact, model, opts_with_context) do
      req_keys =
        supported_provider_options() ++
          [:context, :operation, :model, :provider_options, :api_mod, :receive_timeout]

      timeout = get_timeout_for_model(ReqLLM.Providers.OpenAI.ResponsesAPI, processed_opts)

      request =
        Req.new(
          [
            url: ReqLLM.Providers.OpenAI.ResponsesAPI.compact_path(),
            method: :post,
            receive_timeout: timeout
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: Keyword.get(processed_opts, :base_url, base_url()),
              api_mod: ReqLLM.Providers.OpenAI.ResponsesAPI,
              operation: :compact
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    case ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts) do
      {:error, %ReqLLM.Error.Invalid.Parameter{parameter: param}} ->
        custom_param = String.replace(param, inspect(__MODULE__), "OpenAI provider")
        {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: custom_param)}

      result ->
        result
    end
  end

  defp prepare_json_schema_request(model_spec, prompt, compiled_schema, opts) do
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

    opts_with_format =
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
      |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, fallback: 4096)
      |> Keyword.put(:operation, :object)

    prepare_request(:chat, model_spec, prompt, opts_with_format)
  end

  @dialyzer {:nowarn_function, prepare_strict_tool_request: 4}
  defp prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts) do
    structured_output_tool =
      ReqLLM.Tool.new!(
        name: "structured_output",
        description: "Generate structured output matching the provided schema",
        parameter_schema: compiled_schema.schema,
        strict: true,
        callback: fn _args -> {:ok, "structured output generated"} end
      )

    opts_with_tool =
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
      |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, fallback: 4096)
      |> Keyword.put(:operation, :object)

    prepare_request(:chat, model_spec, prompt, opts_with_tool)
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
    {opts1, warns} = ReqLLM.ParamTransform.apply(opts, steps)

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

  @impl ReqLLM.Provider
  def attach(request, model_input, user_opts) do
    {:ok, %LLMDB.Model{} = model} = ReqLLM.model(model_input)

    if model.provider != __MODULE__.provider_id() do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    credential = resolve_request_credential!(model, user_opts)
    extra_option_keys = ReqLLM.Provider.Defaults.extra_option_keys(__MODULE__)

    request
    |> ReqLLM.Provider.Utils.maybe_put_json_content_type()
    |> maybe_put_authorization_header(credential)
    |> Req.Request.register_options(extra_option_keys)
    |> Req.Request.merge_options(
      ReqLLM.Provider.Defaults.finch_option(request) ++
        [
          model: model.provider_model_id || model.id
        ] ++ auth_req_options(credential) ++ user_opts
    )
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> ReqLLM.Step.Error.attach()
    |> Req.Request.prepend_request_steps(llm_encode_body: &encode_body/1)
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
  end

  @impl ReqLLM.Provider
  def oauth_provider_id, do: "openai-codex"

  @impl ReqLLM.Provider
  def refresh_oauth_credentials(credentials, opts) do
    ReqLLM.Providers.OpenAI.OAuth.refresh(credentials, opts)
  end

  @doc """
  Custom attach_stream to route reasoning models to /v1/responses endpoint for streaming.
  """
  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, finch_name) do
    case opts[:operation] || :chat do
      :image -> attach_image_stream(model, context, opts, finch_name)
      operation -> attach_planned_stream(model, context, opts, finch_name, operation)
    end
  end

  defp attach_image_stream(model, context, opts, finch_name) do
    with :ok <- ReqLLM.Images.OpenAICompatible.validate_options(opts),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_stream_options(opts) do
      processed_opts =
        ReqLLM.Provider.Options.process_stream!(__MODULE__, :image, model, context, opts)

      ReqLLM.Providers.OpenAI.ImagesAPI.attach_stream(model, context, processed_opts, finch_name)
    end
  end

  defp attach_planned_stream(model, context, opts, finch_name, operation) do
    stream_opts = Keyword.put(opts, :stream, true)

    with {:ok, resolved_model} <- ReqLLM.model(model),
         {:ok, plan} <- plan_declared_request(resolved_model, operation, context, stream_opts) do
      processed_opts =
        ReqLLM.Provider.Options.process_stream!(
          __MODULE__,
          operation,
          model,
          context,
          opts
        )

      case plan.api_module.attach_stream(model, context, processed_opts, finch_name) do
        {:ok, %Finch.Request{} = request} ->
          {:ok,
           Finch.Request.put_private(
             request,
             :req_llm_request_plan,
             request_plan_metadata(plan)
           )}

        result ->
          result
      end
    end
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
    with {:ok, resolved_model} <- ReqLLM.model(model) do
      plan_declared_request(resolved_model, operation, context, plan_opts)
    end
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
  def auth_header_list(credential), do: [{"Authorization", "Bearer " <> credential.token}]

  @doc false
  def auth_req_options(:none), do: []
  def auth_req_options(credential), do: [auth: {:bearer, credential.token}]

  @doc """
  Custom body encoding that delegates to the selected API module.
  """
  @impl ReqLLM.Provider
  def encode_body(request) do
    api_mod = request.options[:api_mod] || ReqLLM.Providers.OpenAI.ChatAPI
    api_mod.encode_body(request)
  end

  @doc """
  Custom decode_response to delegate to the selected API module.

  Auto-detects the API type from the response body if not already set.
  This is important for fixture replay where api_mod isn't set during prepare_request.
  """
  @impl ReqLLM.Provider
  def decode_response({req, resp}) do
    api_mod = req.options[:api_mod] || detect_api_from_response(resp)

    case api_mod.decode_response({req, resp}) do
      {req2, %Req.Response{} = resp2} ->
        {req2, stamp_api_type_on_response(resp2, api_type_for_mod(api_mod))}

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

  defp stamp_api_type_on_response(%Req.Response{body: %ReqLLM.Response{} = body} = resp, type) do
    meta = body.provider_meta || %{}

    if has_api_type?(meta) do
      resp
    else
      %{resp | body: %{body | provider_meta: Map.put(meta, "api_type", type)}}
    end
  end

  defp stamp_api_type_on_response(resp, _type), do: resp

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

  defp maybe_put_authorization_header(request, :none),
    do: ReqLLM.Auth.validate_request!(request, :none)

  defp maybe_put_authorization_header(request, credential) do
    Req.Request.put_header(request, "authorization", "Bearer #{credential.token}")
  end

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

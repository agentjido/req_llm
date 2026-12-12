defmodule ReqLLM.Providers.Google do
  @moduledoc """
  Google Gemini provider – built on the OpenAI baseline defaults with Gemini-specific customizations.

  ## Implementation

  Uses built-in defaults with custom encoding/decoding to translate between OpenAI format and Gemini API format.

  ## Google-Specific Extensions

  Beyond standard OpenAI parameters, Google supports:
  - `google_api_version` - Select API version ("v1" or "v1beta"). Defaults to "v1" for production stability.
    Set to "v1beta" to enable beta features like Google Search grounding.
  - `google_safety_settings` - List of safety filter configurations
  - `google_candidate_count` - Number of response candidates to generate (default: 1)
  - `google_grounding` - Enable Google Search grounding (built-in web search). Requires `google_api_version: "v1beta"`.
    Gemini 3 and later can combine grounding with function tools. In this mode, `:auto`
    uses Gemini's `VALIDATED` mode. Reuse the response context to carry the tool history
    into the next request. Keep the assistant message intact to replay its signed parts.
  - `google_thinking_budget` - Thinking token budget for Gemini 2.5 models (cannot be combined with `google_thinking_level`)
  - `google_include_thoughts` - Whether chat requests ask for thought summaries (default: `true`)
  - `google_api` - Select Google API surface (`:generate_content` or `:interactions`). Defaults to `:generate_content` unless Interactions-only options (such as `previous_interaction_id`, `store`, `agent`, or `background`) are set.
  - `google_thinking_level` - Thinking level for Gemini 3+ models (`:minimal`, `:low`, `:medium`, `:high`, and `:xhigh` on supported Gemini 4 Hydrogen models). Cannot be combined with `google_thinking_budget`
  - `cached_content` - Reference to cached content for 90% cost savings (see Context Caching below)
  - `dimensions` - Number of dimensions for embedding vectors
  - `task_type` - Task type for embeddings (e.g., RETRIEVAL_QUERY)
  - `response_modalities` - Control output modalities for image generation (e.g., ["IMAGE"] for image-only)

  See `provider_schema/0` for the complete Google-specific schema and
  `ReqLLM.Provider.Options` for inherited OpenAI parameters.

  ## Text Thought Signatures

  Gemini can attach `thoughtSignature` to ordinary text as well as thinking
  and function-call parts. Text signatures are retained in
  `ReqLLM.Message.ContentPart` metadata under `:thought_signature` and in
  decoded text `ReqLLM.StreamChunk` metadata under the same key.

  Signed text parts retain their boundaries, including empty text parts that
  carry only a signature. Buffered and assembled streaming responses keep
  these parts in both `response.message` and `response.context`. Reusing the
  context sends each signature back on its original text part. Google Vertex
  AI Gemini uses the same behavior. Rebuilding history from `Response.text/1`
  alone discards signatures and part boundaries.

  ## Context Caching

  Gemini models support explicit context caching to reduce costs by up to 90% when reusing large amounts of content:

      # Create a cache with large context
      {:ok, cache} = ReqLLM.Providers.Google.CachedContent.create(
        provider: :google,
        model: "gemini-2.5-flash",
        api_key: System.get_env("GOOGLE_API_KEY"),
        contents: [%{role: "user", parts: [%{text: large_document}]}],
        system_instruction: "You are a helpful assistant.",
        ttl: "3600s"
      )

      # Use the cache in requests (90% discount on cached tokens!)
      {:ok, response} = ReqLLM.generate_text(
        "google:gemini-2.5-flash",
        "Question about the document?",
        provider_options: [cached_content: cache.name]
      )

      # Check token usage - note the cached_tokens field
      IO.inspect(response.usage)
      # %{input_tokens: 50, cached_tokens: 10000, output_tokens: 100, ...}

  See `ReqLLM.Providers.Google.CachedContent` for full API documentation.

  ## Interactions API

  Opt into Google's stateful Interactions API (`/{api_version}/interactions`, `Api-Revision: 2026-05-20`) with `provider_options: [google_api: :interactions]` or by passing Interactions-only options such as `previous_interaction_id`, `store`, `agent`, or `background`:

      {:ok, turn1} = ReqLLM.generate_text(
        "google:gemini-4-hydrogen",
        "My project is ReqLLM.",
        provider_options: [google_api: :interactions]
      )

      {:ok, turn2} = ReqLLM.generate_text(
        "google:gemini-4-hydrogen",
        "What project did I mention?",
        provider_options: [previous_interaction_id: turn1.id]
      )

  See `ReqLLM.Providers.Google.InteractionsAPI` for lifecycle operations (`get/2`, `cancel/2`, `delete/2`, `wait/2`, `stream/2`) and `guides/google.md` for all options.

  ## API Version Selection

  The provider defaults to Google's v1beta API which supports all features including function calling
  (tools) and Google Search grounding. For legacy compatibility, you can force v1 by setting
  `google_api_version: "v1"`, but note that v1 does not support function calling or grounding:

      ReqLLM.generate_text(
        "google:gemini-2.5-flash",
        "What are today's tech headlines?",
        provider_options: [
          google_grounding: %{enable: true}
        ]
      )

  **Note**: Setting `google_api_version: "v1"` with function calling (tools) or grounding will return an error.

  ## Configuration

      # Add to .env file
      GOOGLE_API_KEY=AIza...
  """

  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.ModelSupport
  alias ReqLLM.Providers.Google.Options
  alias ReqLLM.Providers.Google.RequestEncoder
  alias ReqLLM.Providers.Google.RequestPreparation
  alias ReqLLM.Providers.Google.ResponseDecoder
  alias ReqLLM.Providers.Google.StreamDecoder
  alias ReqLLM.Providers.Google.Usage

  use ReqLLM.Provider,
    id: :google,
    default_base_url: "https://generativelanguage.googleapis.com/v1beta",
    default_env_key: "GOOGLE_API_KEY"

  @provider_schema [
    google_api_version: [
      type: {:in, ["v1", "v1beta"]},
      doc:
        "Google API version. Default is 'v1beta'. Set to 'v1' only if you need legacy API behavior. Note: function calling (tools) and grounding require 'v1beta'."
    ],
    google_safety_settings: [
      type: {:list, :map},
      doc: "Safety filter settings for content generation"
    ],
    google_candidate_count: [
      type: :pos_integer,
      doc: "Number of response candidates to generate (Gemini 2.x only; defaults to 1)"
    ],
    google_thinking_budget: [
      type: :non_neg_integer,
      doc:
        "Thinking token budget for Gemini 2.5 models (0 disables thinking, omit for dynamic). Cannot be combined with google_thinking_level."
    ],
    google_include_thoughts: [
      type: :boolean,
      default: true,
      doc:
        "Request thought summaries for chat when thinking is configured. Does not change the thinking budget or level."
    ],
    google_thinking_level: [
      type: {:or, [:atom, :string]},
      doc:
        "Thinking level for Gemini 3+ models or Interactions API (e.g. :minimal, :low, :medium, :high, :xhigh, or string equivalents). Cannot be combined with google_thinking_budget."
    ],
    google_grounding: [
      type: :map,
      doc:
        "Enable Google Search grounding - allows model to search the web. Set to %{enable: true} for modern models, or %{dynamic_retrieval: %{mode: \"MODE_DYNAMIC\", dynamic_threshold: 0.7}} for Gemini 1.5 legacy support. Requires v1beta (default)."
    ],
    google_url_context: [
      type: :boolean,
      doc:
        "Enable URL context grounding - allows model to fetch and use content from specific URLs. Requires v1beta (default)."
    ],
    dimensions: [
      type: :pos_integer,
      doc:
        "Number of dimensions for the embedding vector (128-3072, recommended: 768, 1536, or 3072)"
    ],
    task_type: [
      type: :string,
      doc:
        "Task type for embedding (e.g., RETRIEVAL_QUERY, RETRIEVAL_DOCUMENT, SEMANTIC_SIMILARITY)"
    ],
    cached_content: [
      type: :string,
      doc:
        "Reference to a previously created cached content. Use the cache name/ID returned from CachedContent creation API."
    ],
    google_auth_header: [
      type: :boolean,
      default: true,
      doc:
        "Use x-goog-api-key header for authentication (default). Set to false to use the URL query parameter for compatibility with proxies that require it."
    ],
    response_modalities: [
      type: {:list, {:in, ["TEXT", "IMAGE"]}},
      doc:
        "Control output modalities for image generation. List of \"TEXT\" and/or \"IMAGE\". Default is [\"TEXT\", \"IMAGE\"]. Use [\"IMAGE\"] for image-only responses."
    ],
    google_api: [
      type: {:in, [:generate_content, :interactions, "generate_content", "interactions"]},
      doc:
        "Google API surface (:generate_content or :interactions). Defaults to :generate_content unless Interactions options are set."
    ],
    previous_interaction_id: [
      type: :string,
      doc:
        "Prior interaction ID to continue a stateful multi-turn conversation via Interactions API."
    ],
    store: [
      type: :boolean,
      doc: "Whether Google stores the interaction for retrieval and chaining (Interactions API)."
    ],
    agent: [
      type: :string,
      doc:
        "Managed agent identifier for Interactions API (for example, \"deep-research-pro-preview-12-2025\")."
    ],
    agent_config: [
      type: {:map, {:or, [:atom, :string]}, :any},
      doc: "Managed agent configuration map for Interactions API requests."
    ],
    environment: [
      type: {:or, [:string, {:map, {:or, [:atom, :string]}, :any}]},
      doc: "Environment identifier or configuration for agent Interactions requests."
    ],
    background: [
      type: :boolean,
      doc: "Run the interaction asynchronously in the background (Interactions API)."
    ],
    service_tier: [
      type: {:or, [:atom, :string]},
      doc: "Service tier for Interactions requests (:flex, :standard, or :priority)."
    ],
    continuation_token: [
      type: :string,
      doc: "Continuation token for multi-step Interactions API calls."
    ],
    last_event_id: [
      type: :string,
      doc: "SSE event ID from which to resume an Interactions stream."
    ],
    interactions_resume_id: [
      type: :string,
      doc: "Interaction ID for GET stream resume routing."
    ],
    response_format: [
      type:
        {:or,
         [{:map, {:or, [:atom, :string]}, :any}, {:list, {:map, {:or, [:atom, :string]}, :any}}]},
      doc: "Response format specification for Interactions API."
    ],
    google_search_types: [
      type: {:list, {:or, [:atom, :string]}},
      doc:
        "Search types for Google Search built-in tool in Interactions API (web_search, image_search, etc.)."
    ],
    google_code_execution: [
      type: {:or, [:boolean, {:map, {:or, [:atom, :string]}, :any}]},
      doc: "Enable server-side code execution tool in Interactions API."
    ],
    google_file_search: [
      type: {:map, {:or, [:atom, :string]}, :any},
      doc: "Configuration map for file_search built-in tool in Interactions API."
    ],
    google_mcp_servers: [
      type: {:list, {:map, {:or, [:atom, :string]}, :any}},
      doc: "List of MCP server tool configurations for Interactions API."
    ],
    labels: [
      type: {:map, {:or, [:atom, :string]}, :string},
      doc: "Custom metadata labels for the request as key-value string pairs."
    ]
  ]

  @doc false
  @spec validate_no_prefill(LLMDB.Model.t(), ReqLLM.Context.t()) :: :ok | {:error, struct()}
  def validate_no_prefill(model, %ReqLLM.Context{} = context),
    do: Options.validate_no_prefill(model, context)

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.RequestPlan.wire_protocol()
  def resolved_wire_protocol(_model, operation, opts) when operation in [:chat, :object] do
    case InteractionsAPI.resolve_mode(opts) do
      {:ok, :interactions} -> :google_interactions
      {:ok, :generate_content} -> :google_gemini
      {:error, _error} -> :provider
    end
  end

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(_model), do: :google_budget

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, google_reasoning: :google_budget)

  @doc false
  @spec resolved_response_builder(LLMDB.Model.t()) :: module()
  def resolved_response_builder(_model), do: ReqLLM.Providers.Google.ResponseBuilder

  @doc false
  @spec resolved_reasoning_advisory_rules() :: ReqLLM.Provider.Reasoning.advisory_rules()
  def resolved_reasoning_advisory_rules, do: [effort: :gemini_thinking_level]

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:image]

  @doc false
  @spec resolved_object_json_mode?(term()) :: boolean()
  def resolved_object_json_mode?(canonical_json),
    do: get_in(canonical_json, ["generationConfig", "responseMimeType"]) == "application/json"

  @long_context_threshold 200_000
  @tiered_token_pricing %{
    "gemini-2.5-computer-use-preview-10-2025" => %{
      input: {1.25, 2.5},
      output: {10.0, 15.0}
    },
    "gemini-2.5-pro" => %{
      input: {1.25, 2.5},
      output: {10.0, 15.0},
      cache_read: {0.125, 0.25}
    }
  }

  @doc false
  @spec resolved_model_normalization(LLMDB.Model.t()) ::
          {:tiered_token_pricing, pos_integer(), map()} | :none
  def resolved_model_normalization(%LLMDB.Model{id: model_id}) do
    case Map.get(@tiered_token_pricing, model_id) do
      nil -> :none
      tiered_rates -> {:tiered_token_pricing, @long_context_threshold, tiered_rates}
    end
  end

  @doc """
  Custom prepare_request for chat operations to use Google's specific endpoints.

  Uses Google's :generateContent and :streamGenerateContent endpoints instead
  of the standard OpenAI /chat/completions endpoint.
  """
  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts),
    do: RequestPreparation.prepare_request(operation, model_spec, input, opts)

  @doc false
  defdelegate prepare_planned_request(plan, prompt), to: RequestPreparation

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["google_decisions"]

  @impl ReqLLM.Provider
  def extract_usage(body, model), do: Usage.extract_usage(body, model)

  def pre_validate_options(operation, model, opts),
    do: Options.pre_validate_options(operation, model, opts)

  @impl ReqLLM.Provider
  def translate_options(operation, model, opts),
    do: Options.translate_options(operation, model, opts)

  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts),
    do: RequestEncoder.build_body(operation, model, input, opts)

  @doc false
  def validate_interactions_gemini_options!(operation, model, opts),
    do: Options.validate_interactions_gemini_options!(operation, model, opts)

  @doc false
  def supports_xhigh_thinking?(model), do: ModelSupport.supports_xhigh_thinking?(model)

  @impl ReqLLM.Provider
  def decode_response(request, response),
    do: ResponseDecoder.decode_response(request, response)

  @doc false
  @spec decode_body(term(), LLMDB.Model.t(), keyword()) ::
          {:ok, term()} | {:error, Exception.t()}
  def decode_body(body, %LLMDB.Model{} = model, opts \\ []),
    do: ResponseDecoder.decode_body(body, model, opts)

  @doc false
  @spec buffered_output(term(), LLMDB.Model.t(), keyword()) :: {[ReqLLM.StreamChunk.t()], map()}
  def buffered_output(body, model, opts), do: ResponseDecoder.buffered_output(body, model, opts)

  @doc false
  def put_raw_finish_provider_meta(%ReqLLM.Response{} = response, body) when is_map(body),
    do: ResponseDecoder.put_raw_finish_provider_meta(response, body)

  @impl ReqLLM.Provider
  def parse_stream_protocol(chunk, state), do: StreamDecoder.parse_stream_protocol(chunk, state)

  @impl ReqLLM.Provider
  def init_stream_state(model), do: StreamDecoder.init_stream_state(model)

  @doc false
  def init_stream_state(model, opts) when is_list(opts),
    do: StreamDecoder.init_stream_state(model, opts)

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, state),
    do: StreamDecoder.decode_stream_event(event, model, state)

  @impl ReqLLM.Provider
  def flush_stream_state(model, state), do: StreamDecoder.flush_stream_state(model, state)

  @impl ReqLLM.Provider
  def decode_stream_event(event, model), do: StreamDecoder.decode_stream_event(event, model)

  @impl ReqLLM.Provider
  def credential_missing?(%ReqLLM.Error.Invalid.Parameter{parameter: param}) do
    String.contains?(param, ":api_key") and
      String.contains?(param, "GOOGLE_API_KEY")
  end

  def credential_missing?(_), do: false
end

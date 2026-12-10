defmodule ReqLLM.Providers.Anthropic do
  @moduledoc """
  Provider implementation for Anthropic Claude models.

  Supports Claude 3 models including:
  - claude-sonnet-4-5-20250929
  - claude-3-5-haiku-20241022
  - claude-3-opus-20240229

  ## Key Differences from OpenAI

  - Uses `/v1/messages` endpoint instead of `/chat/completions`
  - Uses `x-api-key` authentication by default; gateways can select `auth_scheme: :bearer`
  - Different message format with content blocks
  - Different response structure with top-level `role` and `content`
  - System messages are included in the messages array, not separate
  - Tool calls use different format with content blocks

  ## Usage

      iex> ReqLLM.generate_text("anthropic:claude-sonnet-4-5-20250929", "Hello!")
      {:ok, response}

  """

  use ReqLLM.Provider,
    id: :anthropic,
    default_base_url: "https://api.anthropic.com",
    default_env_key: "ANTHROPIC_API_KEY"

  alias ReqLLM.Providers.Anthropic.OptionTranslation
  alias ReqLLM.Providers.Anthropic.PromptCaching
  alias ReqLLM.Providers.Anthropic.Request
  alias ReqLLM.Providers.Anthropic.RequestBody
  alias ReqLLM.Providers.Anthropic.ResponseDecoder
  alias ReqLLM.Providers.Anthropic.StructuredOutput
  alias ReqLLM.Providers.Anthropic.Usage

  @provider_schema [
    auth_scheme: [
      type: {:in, [:x_api_key, :bearer]},
      doc: "Header scheme for API keys: :x_api_key (default) or :bearer"
    ],
    access_token: [
      type: :string,
      doc: "OAuth access token used as Authorization Bearer credential"
    ],
    auth_mode: [
      type: {:in, [:api_key, :oauth]},
      default: :api_key,
      doc: "Authentication mode: :api_key (default) or :oauth"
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
    with_claude_subscription: [
      type: :boolean,
      default: false,
      doc: "Enable Claude Pro/Max subscription compatibility for Anthropic OAuth requests"
    ],
    claude_code_version: [
      type: :string,
      doc: "Claude Code version reported in subscription OAuth user-agent and billing headers"
    ],
    anthropic_top_k: [
      type: :pos_integer,
      doc: "Sample from the top K options for each subsequent token (1-40)"
    ],
    anthropic_version: [
      type: :string,
      doc: "Anthropic API version to use",
      default: "2023-06-01"
    ],
    stop_sequences: [
      type: {:list, :string},
      doc: "Custom sequences that will cause the model to stop generating"
    ],
    anthropic_metadata: [
      type: :map,
      doc: "Optional metadata to include with the request"
    ],
    thinking: [
      type: :map,
      doc:
        "Enable thinking/reasoning for supported models (e.g. %{type: \"enabled\", budget_tokens: 4096})"
    ],
    anthropic_prompt_cache: [
      type: :boolean,
      doc: "Enable Anthropic prompt caching"
    ],
    anthropic_prompt_cache_ttl: [
      type: :string,
      doc: "TTL for cache (\"1h\" for one hour; omit for default ~5m)"
    ],
    anthropic_cache_messages: [
      type: {:or, [:boolean, :integer]},
      doc: """
      Add cache breakpoint at a message position (requires anthropic_prompt_cache: true).
      - `true` or `-1` - last message
      - `-2` - second-to-last, `-3` - third-to-last, etc.
      - `0` - first message, `1` - second, etc.
      """
    ],
    anthropic_structured_output_mode: [
      type: {:in, [:auto, :json_schema, :tool_strict]},
      default: :auto,
      doc: """
      Strategy for structured output generation:
      - `:auto` - Use json_schema when supported (default)
      - `:json_schema` - Force `output_config.format` with json_schema
      - `:tool_strict` - Force strict: true on function tools
      """
    ],
    output_format: [
      type: :map,
      doc: "Internal use: structured output format configuration"
    ],
    output_config: [
      type: :map,
      doc: "Internal use: Anthropic output configuration"
    ],
    anthropic_beta: [
      type: {:list, :string},
      doc: "Internal use: beta feature flags"
    ],
    web_search: [
      type: :map,
      doc: """
      Enable web search tool with optional configuration:
      - `max_uses` - Limit the number of searches per request (integer)
      - `allowed_domains` - List of domains to include (list of strings)
      - `blocked_domains` - List of domains to exclude (list of strings)
      - `user_location` - Map with keys: type, city, region, country, timezone

      Example: %{max_uses: 5, allowed_domains: ["example.com"]}
      """
    ],
    web_fetch: [
      type: :map,
      doc: """
      Enable web fetch tool (web_fetch_20260209) with optional configuration:
      - `max_uses` - Limit the number of fetches per request (integer)
      - `allowed_domains` - List of domains to include (list of strings)
      - `blocked_domains` - List of domains to exclude (list of strings)
      - `max_content_tokens` - Maximum content length in tokens (integer)
      - `citations` - Map with `:enabled` boolean for source citations

      Example: %{max_uses: 3, allowed_domains: ["example.com"]}
      """
    ],
    tool_search: [
      type: :map,
      doc: """
      Enable the server-side tool search tool so tools marked
      `provider_options: [anthropic: [defer_loading: true]]` load on demand:
      - `variant` - `:bm25` (natural-language queries, default) or `:regex`

      Example: %{variant: :bm25}
      """
    ]
  ]

  @impl ReqLLM.Provider
  def refresh_oauth_credentials(credentials, opts) do
    ReqLLM.Providers.Anthropic.OAuth.refresh(credentials, opts)
  end

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, prompt, opts),
    do: Request.prepare_request(operation, model_spec, prompt, opts)

  @impl ReqLLM.Provider
  def attach(request, model, user_opts), do: Request.attach(request, model, user_opts)

  @impl ReqLLM.Provider
  def encode_body(request), do: RequestBody.encode_body(request)

  @impl ReqLLM.Provider
  def decode_response({request, response}),
    do: ResponseDecoder.decode_response({request, response})

  @impl ReqLLM.Provider
  def extract_usage(body, model), do: Usage.extract_usage(body, model)

  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, finch_name),
    do: Request.attach_stream(model, context, opts, finch_name)

  @impl ReqLLM.Provider
  def decode_stream_event(event, model) do
    ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model)
  end

  @impl ReqLLM.Provider
  def init_stream_state(_model) do
    ReqLLM.Providers.Anthropic.Response.init_stream_state()
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, state) do
    ReqLLM.Providers.Anthropic.Response.decode_stream_event(event, model, state)
  end

  @impl ReqLLM.Provider
  def flush_stream_state(model, state) do
    ReqLLM.Providers.Anthropic.Response.flush_stream_state(model, state)
  end

  @impl ReqLLM.Provider
  def translate_options(operation, model, opts),
    do: OptionTranslation.translate_options(operation, model, opts)

  @impl ReqLLM.Provider
  def tool_call_id_policy(operation, model, opts),
    do: OptionTranslation.tool_call_id_policy(operation, model, opts)

  @doc false
  def has_prompt_caching?(opts), do: PromptCaching.has_prompt_caching?(opts)

  @doc false
  def cache_control_meta(opts), do: PromptCaching.cache_control_meta(opts)

  @doc false
  def maybe_apply_prompt_caching(body, opts),
    do: PromptCaching.maybe_apply_prompt_caching(body, opts)

  @doc false
  def normalize_tool_choice(:auto), do: %{type: "auto"}
  def normalize_tool_choice(:required), do: %{type: "any"}
  def normalize_tool_choice(:none), do: %{type: "none"}
  def normalize_tool_choice("auto"), do: %{type: "auto"}
  def normalize_tool_choice("required"), do: %{type: "any"}
  def normalize_tool_choice("none"), do: %{type: "none"}
  def normalize_tool_choice({:tool, name}) when is_binary(name), do: %{type: "tool", name: name}
  def normalize_tool_choice(%{type: _} = choice), do: choice
  def normalize_tool_choice(%{"type" => _} = choice), do: choice

  @doc """
  Convert a ReqLLM.Tool to Anthropic's tool format.

  This is made public so that Bedrock and Vertex formatters can reuse it.
  """
  def tool_to_anthropic_format(%ReqLLM.Tool{} = tool) do
    tool
    |> ReqLLM.Tool.to_schema(:anthropic)
    |> Map.new(fn
      {key, value} when is_binary(key) ->
        case existing_atom(key) do
          nil -> {key, value}
          atom_key -> {atom_key, value}
        end

      pair ->
        pair
    end)
  end

  def tool_to_anthropic_format(%{name: _, description: _, input_schema: _} = tool), do: tool

  def tool_to_anthropic_format(%{"name" => _, "description" => _, "input_schema" => _} = tool),
    do: tool

  defp existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  @doc false
  def build_tool_search_tool(config) when is_map(config) do
    case Map.get(config, :variant, :bm25) do
      :bm25 -> %{type: "tool_search_tool_bm25_20251119", name: "tool_search_tool_bm25"}
      :regex -> %{type: "tool_search_tool_regex_20251119", name: "tool_search_tool_regex"}
    end
  end

  @doc """
  Maps reasoning effort levels to token budgets.

  This is the canonical source of truth for Anthropic reasoning effort mappings,
  used by all providers hosting Anthropic models.

  - `:minimal` → 512 tokens
  - `:low` → 1,024 tokens
  - `:medium` → 2,048 tokens
  - `:high` → 4,096 tokens
  - `:xhigh` and `:max` → 8,192 tokens for legacy fixed-budget models

  ## Examples

      iex> ReqLLM.Providers.Anthropic.map_reasoning_effort_to_budget(:low)
      1024

      iex> ReqLLM.Providers.Anthropic.map_reasoning_effort_to_budget("medium")
      2048
  """
  def map_reasoning_effort_to_budget(effort),
    do: OptionTranslation.map_reasoning_effort_to_budget(effort)

  @doc false
  def determine_output_mode(model, opts), do: StructuredOutput.determine_output_mode(model, opts)

  @doc false
  def has_other_tools?(opts), do: StructuredOutput.has_other_tools?(opts)

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(_model, operation, _opts) when operation in [:chat, :object],
    do: :anthropic_messages

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(_model), do: :anthropic_thinking

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, anthropic_thinking: :anthropic_thinking)

  @doc false
  @spec resolved_response_builder(LLMDB.Model.t()) :: module()
  def resolved_response_builder(_model), do: ReqLLM.Providers.Anthropic.ResponseBuilder

  @doc false
  @spec resolved_reasoning_advisory_rules() :: ReqLLM.Provider.Reasoning.advisory_rules()
  def resolved_reasoning_advisory_rules, do: [budget: :thinking_budget]

  @doc false
  @spec resolved_pricing_fact_keys() :: [atom()]
  def resolved_pricing_fact_keys, do: [:service_tier, :inference_geo, :speed]

  @doc false
  @spec resolved_pricing_metadata(term()) :: map() | nil
  def resolved_pricing_metadata(%ReqLLM.Response{provider_meta: meta}), do: meta
  def resolved_pricing_metadata(%{"usage" => usage}), do: usage
  def resolved_pricing_metadata(_body), do: nil

  @doc false
  @spec resolved_pricing_context(String.t() | URI.t() | nil, map() | nil, term(), term()) ::
          map()
  def resolved_pricing_context(url, metadata, pricing_context, request_body),
    do: ReqLLM.PricingContext.from_anthropic(url, metadata, pricing_context, request_body)

  @doc false
  @spec resolved_request_surface(term(), LLMDB.Model.t()) ::
          {:ok, :anthropic_messages, module(), []} | :error
  def resolved_request_surface(protocol, _model) when protocol in [nil, "anthropic_messages"],
    do: {:ok, :anthropic_messages, __MODULE__, []}

  def resolved_request_surface(_protocol, _model), do: :error
end

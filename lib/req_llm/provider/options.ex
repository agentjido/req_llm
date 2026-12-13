defmodule ReqLLM.Provider.Options do
  require Logger

  @moduledoc """
  Runtime generation options processing for ReqLLM providers.

  This module handles only the core generation options that are truly universal
  across providers, plus the orchestration logic for validation, translation,
  and provider-specific option handling.

  ## Design Principles

  1. **Universal Core**: Only include options supported by most major providers
  2. **Provider Extensions**: Allow providers to define their own options via `provider_schema/0`
  3. **Clean Separation**: Metadata (capabilities, costs) belongs in separate modules

  ## Core Options

  The following options are considered universal:
  - `temperature`, `max_tokens` - Basic sampling control
  - `top_p`, `top_k` - Advanced sampling
  - `frequency_penalty`, `presence_penalty` - Repetition control
  - `seed`, `stop` - Deterministic generation and control
  - `tools`, `tool_choice` - Function calling
  - `reasoning_effort`, `reasoning_token_budget` - Reasoning controls
  - `n`, `stream` - Output control
  - `user` - Tracking/identification

  ## Provider-Specific Options

  Providers can extend the schema via:
  ```elixir
  def provider_schema do
    NimbleOptions.new!([
      dimensions: [type: :pos_integer, doc: "Embedding dimensions"],
      custom_param: [type: :string, doc: "Provider-specific parameter"]
    ])
  end
  ```

  Request options accept both the legacy flat provider container and an additive
  provider-keyed form:

  ```elixir
  provider_options: [reasoning_summary: "auto"]
  provider_options: [openai: [reasoning_summary: "auto"]]
  ```

  Namespaces use the selected ReqLLM provider identity. Hosted and compatible
  providers therefore use names such as `:azure`, `:google_vertex`, and
  `:openrouter`, rather than an upstream wire protocol such as `:openai` or
  `:google`.

  ## Usage

  The main entry point is `process/4` which handles the complete pipeline:
  ```elixir
  {:ok, processed_opts} = Options.process(MyProvider, :chat, model, user_opts)
  ```
  """

  # Core generation options - only truly universal parameters
  @generation_options_schema NimbleOptions.new!(
                               # Basic sampling (supported by virtually all providers)
                               temperature: [
                                 type: :float,
                                 doc: "Controls randomness in output (0.0 to 2.0)"
                               ],
                               max_tokens: [
                                 type: :pos_integer,
                                 doc: "Maximum number of tokens to generate"
                               ],

                               # Model specific base_url
                               base_url: [
                                 type: :string,
                                 doc:
                                   "Allows base_url to be specified on a per model basis.  Commonly used for locally hosted llm servers, i.e. vLLM, etc."
                               ],

                               # Advanced sampling (widely supported)
                               top_p: [
                                 type: :float,
                                 doc: "Nucleus sampling parameter (0.0 to 1.0)"
                               ],
                               top_k: [
                                 type: :pos_integer,
                                 doc: "Top-k sampling parameter"
                               ],

                               # Repetition control (OpenAI, Anthropic, others)
                               frequency_penalty: [
                                 type: :float,
                                 doc: "Penalize tokens based on frequency (-2.0 to 2.0)"
                               ],
                               presence_penalty: [
                                 type: :float,
                                 doc: "Penalize tokens based on presence (-2.0 to 2.0)"
                               ],

                               # Control parameters
                               seed: [
                                 type: :pos_integer,
                                 doc: "Random seed for deterministic generation"
                               ],
                               stop: [
                                 type: {:or, [:string, {:list, :string}]},
                                 doc: "Stop sequences to end generation"
                               ],
                               user: [
                                 type: :string,
                                 doc: "User identifier for tracking and abuse detection"
                               ],

                               # System prompt (widely supported)
                               system_prompt: [
                                 type: :string,
                                 doc: "System prompt to set context and instructions"
                               ],
                               cache: [
                                 type: :any,
                                 doc: "Application-layer cache backend implementing ReqLLM.Cache"
                               ],
                               cache_key: [
                                 type: :any,
                                 doc: "Explicit cache key for application-layer response caching"
                               ],
                               cache_ttl: [
                                 type: :non_neg_integer,
                                 doc: "TTL in seconds for application-layer response caching"
                               ],
                               cache_options: [
                                 type: {:or, [:map, :keyword_list]},
                                 default: [],
                                 doc: "Options passed through to ReqLLM.Cache callbacks"
                               ],
                               json_repair: [
                                 type: :boolean,
                                 default: true,
                                 doc:
                                   "Attempt light JSON repair for structured outputs before failing decode"
                               ],

                               # Canonical reasoning controls
                               reasoning_effort: [
                                 type:
                                   {:in,
                                    [
                                      :none,
                                      :minimal,
                                      :low,
                                      :medium,
                                      :high,
                                      :xhigh,
                                      :max,
                                      :default
                                    ]},
                                 doc:
                                   "Computational effort for reasoning models (higher = more thinking)"
                               ],
                               reasoning_token_budget: [
                                 type: :pos_integer,
                                 doc:
                                   "Maximum tokens allocated for internal reasoning/thinking processes"
                               ],

                               # Function/tool calling (widely supported)
                               tools: [
                                 type: {:list, :any},
                                 doc: "List of available tools/functions"
                               ],
                               tool_choice: [
                                 type: {:or, [:string, :atom, :map]},
                                 doc:
                                   "Tool selection strategy (auto, none, required, or %{type: \"tool\", name: name})"
                               ],

                               # Output control
                               output: [
                                 type: :any,
                                 doc:
                                   "ReqLLM.Output descriptor for text, object, array, choice, or JSON generation"
                               ],
                               output_validation: [
                                 type: {:in, [:compatible, :warn, :strict]},
                                 doc:
                                   "Final output validation policy; omission preserves compatible V1 behavior"
                               ],
                               output_repair: [
                                 type: {:fun, 1},
                                 doc:
                                   "One-shot local callback for repairing an invalid complete structured output"
                               ],
                               n: [
                                 type: :pos_integer,
                                 default: 1,
                                 doc: "Number of completions to generate"
                               ],
                               stream: [
                                 type: :boolean,
                                 default: false,
                                 doc: "Enable streaming responses"
                               ],
                               tool_call_id_compat: [
                                 type: {:in, [:auto, :sanitize, :strict, :passthrough]},
                                 default: :auto,
                                 doc:
                                   "Tool call ID compatibility mode for cross-provider contexts"
                               ],

                               # Provider-specific options container
                               provider_options: [
                                 type: {:or, [:map, {:list, :any}]},
                                 doc:
                                   "Provider-specific options as a flat keyword/map or provider-keyed namespace"
                               ],

                               # Internal streaming orchestration options
                               stream_transport: [
                                 type: {:in, [:http, :websocket, :in_process]},
                                 doc: "Internal streaming transport selected by ReqLLM.Streaming"
                               ],
                               defer_http_events_until_telemetry?: [
                                 type: :boolean,
                                 doc:
                                   "Internal streaming flag used by ReqLLM.Streaming telemetry coordination"
                               ],

                               # Streaming request hook
                               on_finch_request: [
                                 type: {:fun, 1},
                                 doc:
                                   "Callback `(Finch.Request.t() -> Finch.Request.t())` applied to the streaming request just before it is sent. Applied after the global `finch_request_adapter` config. See `ReqLLM.FinchRequestAdapter` for the config-level equivalent."
                               ],

                               # Framework options
                               on_unsupported: [
                                 type: {:in, [:warn, :error, :ignore]},
                                 doc: "How to handle unsupported parameter translations",
                                 default: :warn
                               ],
                               http_options: [
                                 type: {:or, [:keyword_list, :map]},
                                 doc: "HTTP transport and adapter options for ReqLLM.HTTP.Client"
                               ],
                               telemetry: [
                                 type: {:or, [:map, :keyword_list]},
                                 doc:
                                   "ReqLLM telemetry options. Currently supports [payloads: :none | :raw, conversation_id: String.t(), extra_metadata: map()]"
                               ],

                               # Transport options
                               connect_timeout: [
                                 type: :pos_integer,
                                 doc:
                                   "Timeout for establishing WebSocket connections in milliseconds"
                               ],
                               receive_timeout: [
                                 type: {:or, [:pos_integer, {:in, [:infinity]}]},
                                 doc:
                                   "Timeout for receiving provider data in milliseconds, or :infinity"
                               ],
                               total_timeout: [
                                 type: {:or, [:pos_integer, {:in, [:infinity]}]},
                                 doc:
                                   "Optional total model-call timeout in milliseconds, including retries"
                               ],
                               stream_idle_timeout: [
                                 type: {:or, [:pos_integer, {:in, [:infinity]}]},
                                 doc:
                                   "Optional timeout between semantic streaming updates in milliseconds"
                               ],
                               max_retries: [
                                 type: :non_neg_integer,
                                 default: 3,
                                 doc:
                                   "Maximum number of retry attempts for transient network errors. Set to 0 to disable retries."
                               ],
                               retry_statuses: [
                                 type: {:list, :pos_integer},
                                 doc:
                                   "HTTP statuses that non-streaming requests retry. Defaults to [408, 429, 500, 502, 503, 504, 529]; [] retries transport errors only."
                               ]
                             )

  # Internal keys that bypass validation (framework concerns)
  @internal_keys [
    :pricing_context,
    :api_key,
    :access_token,
    :on_finch_request,
    :auth_mode,
    :oauth_file,
    :auth_file,
    :oauth_http_options,
    :base_url,
    :on_unsupported,
    :fixture,
    :http_options,
    :telemetry,
    :compiled_schema,
    :operation,
    :text,
    :context
  ]

  @stream_request_option_keys [
    :api_mod,
    :auth,
    :finch,
    :json,
    :model,
    :model_family,
    :params,
    :pool_timeout,
    :response_formatter,
    :retry,
    :retry_log_level,
    :telemetry_original_opts,
    :xai_api_type
  ]

  @doc """
  Returns the core generation options schema.
  """
  def generation_schema, do: @generation_options_schema

  @doc false
  @spec common_operation_options(keyword()) :: keyword()
  def common_operation_options(opts \\ []) do
    exclude = Keyword.get(opts, :exclude, [])
    receive_timeout_type = Keyword.get(opts, :receive_timeout_type, :pos_integer)

    receive_timeout_doc =
      Keyword.get(
        opts,
        :receive_timeout_doc,
        "Timeout for receiving HTTP responses in milliseconds"
      )

    receive_timeout_spec =
      [type: receive_timeout_type, doc: receive_timeout_doc]
      |> maybe_put_default(Keyword.fetch(opts, :receive_timeout_default))

    base = [
      provider_options: [
        type: {:or, [:map, {:list, :any}]},
        doc:
          Keyword.get(
            opts,
            :provider_options_doc,
            "Provider-specific options (keyword list or map)"
          ),
        default: []
      ],
      http_options: [
        type: {:or, [:map, {:list, :any}]},
        doc: "HTTP transport and adapter options (keyword list or map)",
        default: []
      ],
      telemetry: [
        type: {:or, [:map, {:list, :any}]},
        doc: "ReqLLM telemetry options (for example, [payloads: :raw])",
        default: []
      ],
      receive_timeout: receive_timeout_spec,
      total_timeout: [
        type: {:or, [:pos_integer, {:in, [:infinity]}]},
        doc: "Optional total model-call timeout in milliseconds, including retries"
      ],
      max_retries: [
        type: :non_neg_integer,
        default: 3,
        doc:
          "Maximum number of retry attempts for transient network errors. Set to 0 to disable retries."
      ],
      on_unsupported: [
        type: {:in, [:warn, :error, :ignore]},
        default: :warn,
        doc: "How to handle provider option translation warnings"
      ],
      fixture: [
        type: {:or, [:string, {:tuple, [:atom, :string]}]},
        doc: "HTTP fixture for testing (provider inferred from model if string)"
      ]
    ]

    Keyword.drop(base, exclude)
  end

  @doc false
  @spec provider_option(keyword(), atom(), term()) :: term()
  def provider_option(opts, key, default \\ nil) when is_list(opts) and is_atom(key) do
    case Keyword.get(opts, :provider_options, []) do
      provider_opts when is_list(provider_opts) ->
        if Keyword.keyword?(provider_opts) do
          Keyword.get(provider_opts, key, default)
        else
          default
        end

      provider_opts when is_map(provider_opts) ->
        ReqLLM.MapAccess.get(provider_opts, key, default)

      _other ->
        default
    end
  end

  @doc """
  Main processing function - validates, translates, and composes options.

  This is the primary public API for option processing. It handles:
  1. Provider key collision detection (prevents shadowing core options)
  2. Validation against composed schema (core + provider options)
  3. Provider-specific option translation
  4. Internal option preservation
  5. Error wrapping for consistency

  ## Parameters
  - `provider_mod` - Provider module implementing the Provider behavior
  - `operation` - Operation type (:chat, :embedding, :object, etc.)
  - `model` - ReqLLM.Model struct
  - `opts` - Raw user options keyword list

  ## Returns
  `{:ok, processed_opts}` or `{:error, wrapped_error}`

  ## Examples
      {:ok, model} = ReqLLM.model("openai:gpt-4")

      opts = [
        temperature: 0.7,
        provider_options: [dimensions: 512, encoding_format: "float"]
      ]
      {:ok, processed} = Options.process(MyProvider, :chat, model, opts)
  """
  @spec process(module(), atom(), LLMDB.Model.t(), keyword()) ::
          {:ok, keyword()} | {:error, term()}
  def process(provider_mod, operation, model, opts),
    do: process(provider_mod, operation, model, opts, nil)

  @doc false
  def prepare_input(opts, context, operation, true) do
    opts
    |> strip_stream_request_options()
    |> Keyword.merge(context: context, operation: operation, stream: true)
  end

  def prepare_input(opts, context, _operation, false) do
    Keyword.put(opts, :context, context)
  end

  @doc false
  def process_plan(plan, operation, opts),
    do: process(plan.provider_module, operation, plan.model, opts, plan)

  defp process(provider_mod, operation, model, opts, plan) do
    processed_opts = process!(provider_mod, operation, model, opts, plan)
    {:ok, processed_opts}
  rescue
    error in [NimbleOptions.ValidationError] ->
      enhanced_error = enhance_validation_error(error, provider_mod, opts)
      {:error, ReqLLM.Error.Unknown.Unknown.exception(error: enhanced_error)}

    error ->
      {:error, error}
  end

  @doc """
  Same as process/4 but raises on error.
  """
  @spec process!(module(), atom(), LLMDB.Model.t(), keyword()) :: keyword()
  def process!(provider_mod, operation, model, opts),
    do: process!(provider_mod, operation, model, opts, nil)

  defp process!(provider_mod, operation, model, opts, plan) do
    opts = normalize_http_options!(opts)
    {internal_opts, user_opts} = Keyword.split(opts, @internal_keys)

    {user_opts, namespace_warnings} =
      ReqLLM.Provider.Options.Namespace.normalize!(provider_mod, operation, model, user_opts)

    user_opts = normalize_flat_provider_options!(provider_mod, user_opts)
    user_opts = normalize_stream_alias(user_opts)
    user_opts = normalize_legacy_options(user_opts)
    user_opts = maybe_extract_model_options(provider_mod, operation, model, user_opts)

    {schema, hoist_keys} = cached_schema_and_hoist_keys(provider_mod, operation)
    user_opts = auto_hoist_provider_options(hoist_keys, user_opts)

    reasoning_advisory_options = flatten_options_for_advisories(user_opts)

    telemetry_original_opts =
      user_opts
      |> Keyword.merge(Keyword.take(internal_opts, [:telemetry, :context, :text, :operation]))

    {translated_opts, provider_options, callback_warnings, enforceable_warnings} =
      translate(provider_mod, operation, model, user_opts, plan, schema)

    reasoning_advisories =
      ReqLLM.Provider.Reasoning.advisories(
        provider_mod,
        model,
        reasoning_advisory_options,
        translated_opts
      )

    final_opts =
      if provider_options == [] do
        translated_opts
      else
        translated_provider_opts =
          Keyword.take(translated_opts, Keyword.keys(provider_options))

        if translated_provider_opts == [] do
          translated_opts
        else
          Keyword.put(translated_opts, :provider_options, translated_provider_opts)
        end
      end

    final_opts =
      handle_warnings(
        final_opts,
        opts,
        namespace_warnings ++ callback_warnings,
        namespace_warnings ++ enforceable_warnings,
        reasoning_advisories
      )

    final_opts =
      final_opts
      |> Keyword.merge(internal_opts)
      |> validate_context(opts)
      |> inject_base_url_from_registry(model, provider_mod)

    final_opts
    |> Keyword.put(:telemetry_original_opts, telemetry_original_opts)
  end

  @doc """
  Processes options for provider streaming requests.

  Trims internal transport/request keys before running the normal generation
  option pipeline with `stream: true`.
  """
  @spec process_stream!(module(), atom(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
          keyword()
  def process_stream!(provider_mod, operation, model, context, opts) do
    opts
    |> normalize_http_options!()
    |> strip_stream_request_options()
    |> Keyword.merge(stream: true, context: context, operation: operation)
    |> then(&process!(provider_mod, operation, model, &1))
  end

  @doc false
  def validate_http_options(opts) when is_list(opts) do
    opts |> rename_http_options!() |> normalize_http_options_entry()
    :ok
  rescue
    error in ReqLLM.Error.Invalid.Parameter -> {:error, error}
  end

  def validate_http_options(_opts), do: :ok

  @doc false
  @spec normalize_http_options(keyword(), :keyword | :preserve) ::
          {:ok, keyword()} | {:error, Exception.t()}
  def normalize_http_options(opts, format \\ :keyword) do
    {:ok, normalize_http_options!(opts, format)}
  rescue
    error in ReqLLM.Error.Invalid.Parameter -> {:error, error}
  end

  @doc false
  @spec normalize_http_options!(keyword()) :: keyword()
  def normalize_http_options!(opts), do: normalize_http_options!(opts, :keyword)

  defp normalize_http_options!(opts, format) when is_list(opts) do
    renamed = rename_http_options!(opts)
    normalized = normalize_http_options_entry(renamed)

    if Keyword.has_key?(opts, :req_http_options) do
      Logger.warning(":req_http_options is deprecated. Use :http_options instead.")
    end

    case format do
      :preserve -> renamed
      :keyword -> normalized
    end
  end

  defp rename_http_options!(opts) do
    case Keyword.take(opts, [:req_http_options, :http_options]) do
      [req_http_options: value] ->
        List.keyreplace(opts, :req_http_options, 0, {:http_options, value})

      [_, _ | _] ->
        invalid_http_options!("pass only one of :req_http_options and :http_options")

      _ ->
        opts
    end
  end

  defp invalid_http_options!(message) do
    raise ReqLLM.Error.Invalid.Parameter.exception(parameter: message)
  end

  @doc false
  @spec strip_stream_request_options(keyword()) :: keyword()
  def strip_stream_request_options(opts), do: Keyword.drop(opts, @stream_request_option_keys)

  # Public utility functions

  @doc """
  Returns a list of all generation option keys.
  """
  def all_generation_keys do
    @generation_options_schema.schema |> Keyword.keys()
  end

  @doc "Read provider routing options in the same order for execution and diagnostics."
  def routing_options(provider, operation, model, opts) do
    with {:ok, namespaced, warnings} <-
           ReqLLM.Provider.Options.Namespace.normalize(provider, operation, model, opts),
         {:ok, normalized} <- normalize_flat_provider_options(provider, namespaced) do
      {:ok, normalized, warnings}
    end
  end

  @doc false
  @spec normalize_namespaced_provider_options(module(), atom(), LLMDB.Model.t(), keyword()) ::
          {:ok, keyword()} | {:error, Exception.t()}
  def normalize_namespaced_provider_options(provider_mod, operation, model, opts) do
    case ReqLLM.Provider.Options.Namespace.normalize(provider_mod, operation, model, opts) do
      {:ok, normalized, warnings} ->
        log_warnings(warnings)
        {:ok, normalized}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc false
  @spec normalize_flat_provider_options(module(), keyword()) ::
          {:ok, keyword()} | {:error, Exception.t()}
  def normalize_flat_provider_options(provider_mod, opts) do
    {:ok, normalize_flat_provider_options!(provider_mod, opts)}
  rescue
    error -> {:error, error}
  end

  defp base_schema_for_operation(:image), do: ReqLLM.Images.schema()
  defp base_schema_for_operation(:video), do: ReqLLM.Video.schema()

  defp base_schema_for_operation(:embedding) do
    embedding_schema = ReqLLM.Embedding.schema()
    embedding_keys = Keyword.delete(embedding_schema.schema, :return_usage)
    NimbleOptions.new!(embedding_keys)
  end

  defp base_schema_for_operation(:rerank), do: ReqLLM.Rerank.schema()

  defp base_schema_for_operation(_operation), do: @generation_options_schema

  @doc false
  @spec validate_provider_schema_keys!(atom(), keyword()) :: :ok
  def validate_provider_schema_keys!(provider_id, provider_schema_kw)
      when is_list(provider_schema_kw) do
    provider_keys = Keyword.keys(provider_schema_kw)
    core_keys = all_generation_keys() |> Enum.reject(&(&1 == :provider_options))

    collisions = MapSet.intersection(MapSet.new(provider_keys), MapSet.new(core_keys))

    if !Enum.empty?(collisions) do
      collision_list = collisions |> Enum.sort() |> Enum.join(", ")

      raise ReqLLM.Error.Invalid.Parameter.exception(
              parameter:
                "Provider #{provider_id} defines options that shadow core generation options: " <>
                  "#{collision_list}. Provider-specific options must not conflict with core " <>
                  "ReqLLM generation options. Please rename these provider options or move " <>
                  "them to a different namespace."
            )
    end

    :ok
  end

  @doc "Splits generation options and provider options, including the V1 HTTP option name."
  @spec extract_provider_options(keyword()) :: {keyword(), keyword()}
  def extract_provider_options(opts) do
    keys = [:req_http_options | List.delete(all_generation_keys(), :provider_options)]
    Keyword.split(normalize_stream_alias(opts), keys)
  end

  @doc "Returns only the generation options."
  @spec extract_generation_opts(keyword()) :: keyword()
  def extract_generation_opts(opts), do: elem(extract_provider_options(opts), 0)

  @doc "Returns the generation schema for the selected keys."
  @spec generation_subset_schema([atom()]) :: NimbleOptions.t()
  def generation_subset_schema(keys) when is_list(keys) do
    schema = @generation_options_schema.schema

    schema =
      if :req_http_options in keys,
        do: Keyword.put(schema, :req_http_options, schema[:http_options]),
        else: schema

    schema |> Keyword.take(keys) |> NimbleOptions.new!()
  end

  @doc "Selects only the named options."
  @spec filter_generation_options(keyword(), [atom()]) :: keyword()
  defdelegate filter_generation_options(opts, keys), to: Keyword, as: :take

  @doc "Uses defaults for options the caller omitted."
  @spec merge_with_defaults(keyword(), keyword()) :: keyword()
  def merge_with_defaults(opts, defaults), do: Keyword.merge(defaults, opts)

  @doc """
  Validates generation options against a subset of supported keys.

  ## Examples

      iex> ReqLLM.Provider.Options.validate_generation_options(
      ...>   [temperature: 0.7, max_tokens: 100],
      ...>   only: [:temperature, :max_tokens]
      ...> )
      {:ok, [temperature: 0.7, max_tokens: 100]}
  """
  def validate_generation_options(opts, only: keys) when is_list(keys) do
    NimbleOptions.validate(opts, generation_subset_schema(keys))
  end

  @doc """
  Builds a dynamic schema by composing base schema with provider-specific options.

  This function takes a base schema and provider module, creating a unified schema where
  provider-specific options are nested under the :provider_options key with proper validation.

  This is the public API for schema composition and should be used by external modules
  that need to validate options with provider-specific extensions.

  ## Parameters

  - `base_schema` - Base NimbleOptions schema (usually generation_options_schema/0)
  - `provider_mod` - Provider module that may implement provider_schema/0

  ## Examples

      schema = ReqLLM.Provider.Options.compose_schema(
        ReqLLM.Provider.Options.generation_schema(),
        MyProvider
      )
  """
  def compose_schema(base_schema, provider_mod) do
    if base_schema == @generation_options_schema do
      cache_key = {__MODULE__, :composed_schema, provider_mod, :generation}

      case :persistent_term.get(cache_key, :miss) do
        {schema, _hoist_keys} -> schema
        :miss -> compose_schema_internal(base_schema, provider_mod)
      end
    else
      compose_schema_internal(base_schema, provider_mod)
    end
  end

  @doc """
  Returns the effective base URL for the provider based on precedence rules.

  The base URL is determined by the following precedence order (highest to lowest):
  1. `opts[:base_url]` - Explicitly passed in options
  2. Model URL - `model.base_url`
  3. Application config - `Application.get_env(:req_llm, model.provider)[:base_url]`
  4. Provider registry metadata - Loaded from provider's JSON metadata file
  5. Provider default - `provider_mod.default_base_url()`

  ## Parameters

  - `provider_mod` - Provider module implementing the Provider behavior
  - `model` - ReqLLM.Model struct containing provider information
  - `opts` - Options keyword list that may contain :base_url

  ## Examples

      iex> {:ok, model} = ReqLLM.model("openai:gpt-4")
      iex> ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, [])
      "https://api.openai.com/v1"

      iex> opts = [base_url: "https://custom.example.com"]
      iex> ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, opts)
      "https://custom.example.com"
  """
  @spec effective_base_url(module(), LLMDB.Model.t(), keyword()) :: String.t()
  def effective_base_url(provider_mod, %LLMDB.Model{} = model, opts) do
    opts[:base_url] || model.base_url || base_url_from_application_config(model.provider) ||
      base_url_from_provider_metadata(model.provider) || provider_mod.default_base_url()
  end

  @doc """
  Adds a default generated-token limit from model metadata.

  Explicit `:max_tokens`, `:max_completion_tokens`, `:max_output_tokens`, or matching
  nested `:provider_options` values are preserved. When model metadata does not expose
  an output limit, `:fallback` is used if provided.
  """
  @spec put_model_max_tokens_default(keyword(), LLMDB.Model.t() | ReqLLM.model_input(), keyword()) ::
          keyword()
  def put_model_max_tokens_default(opts, model_input, options \\ [])

  def put_model_max_tokens_default(opts, %LLMDB.Model{} = model, options) do
    key = Keyword.get(options, :key, :max_tokens)
    fallback = Keyword.get(options, :fallback)
    output_limit = model_output_limit(model)

    cond do
      token_limit_present?(opts) ->
        opts

      is_integer(output_limit) and output_limit > 0 ->
        Keyword.put(opts, key, normalize_max_tokens_default(model, output_limit, options))

      is_integer(fallback) and fallback > 0 ->
        Keyword.put(opts, key, normalize_max_tokens_default(model, fallback, options))

      true ->
        opts
    end
  end

  def put_model_max_tokens_default(opts, model_input, options) do
    case ReqLLM.model(model_input) do
      {:ok, %LLMDB.Model{} = model} ->
        put_model_max_tokens_default(opts, model, options)

      _ ->
        put_fallback_max_tokens_default(opts, options)
    end
  end

  # Private helper functions

  defp normalize_legacy_options(opts) do
    opts
    |> normalize_stop_sequences()
    |> ReqLLM.Provider.Reasoning.normalize_options()
    |> normalize_tools()
  end

  defp normalize_flat_provider_options!(provider_mod, opts) do
    case Keyword.fetch(opts, :provider_options) do
      {:ok, provider_options} when is_map(provider_options) ->
        normalized = normalize_provider_option_map!(provider_mod, provider_options)
        Keyword.put(opts, :provider_options, normalized)

      _other ->
        opts
    end
  end

  defp normalize_provider_option_map!(provider_mod, provider_options) do
    schema_keys =
      if function_exported?(provider_mod, :provider_schema, 0) do
        provider_mod.provider_schema().schema |> Keyword.keys()
      else
        []
      end

    schema_names = Map.new(schema_keys, &{Atom.to_string(&1), &1})

    provider_options
    |> Enum.map(fn
      {key, value} when is_atom(key) ->
        {key, value}

      {key, value} when is_binary(key) ->
        case Map.fetch(schema_names, key) do
          {:ok, normalized_key} ->
            {normalized_key, value}

          :error ->
            raise ReqLLM.Error.Invalid.Parameter.exception(
                    parameter: "unknown string provider option name"
                  )
        end

      {_key, _value} ->
        raise ReqLLM.Error.Invalid.Parameter.exception(
                parameter: "invalid provider option key; expected an atom or string"
              )
    end)
    |> reject_normalized_map_collisions!()
  end

  defp reject_normalized_map_collisions!(provider_options) do
    keys = Keyword.keys(provider_options)

    if length(keys) == MapSet.size(MapSet.new(keys)) do
      provider_options
    else
      raise ReqLLM.Error.Invalid.Parameter.exception(
              parameter: "provider_options map contains duplicate atom/string option names"
            )
    end
  end

  defp maybe_extract_model_options(_provider_mod, :image, _model, opts), do: opts
  defp maybe_extract_model_options(_provider_mod, :embedding, _model, opts), do: opts
  defp maybe_extract_model_options(_provider_mod, :rerank, _model, opts), do: opts
  defp maybe_extract_model_options(_provider_mod, :video, _model, opts), do: opts

  defp maybe_extract_model_options(provider_mod, operation, model, opts) do
    put_model_max_tokens_default(opts, model,
      provider_module: provider_mod,
      operation: operation
    )
  end

  defp normalize_max_tokens_default(model, limit, options) do
    provider_mod = Keyword.get(options, :provider_module)
    operation = Keyword.get(options, :operation, :chat)

    if is_atom(provider_mod) and
         function_exported?(provider_mod, :normalize_max_tokens_default, 3) do
      provider_mod.normalize_max_tokens_default(operation, model, limit)
    else
      limit
    end
  end

  defp token_limit_present?(opts) do
    Enum.any?([:max_tokens, :max_completion_tokens, :max_output_tokens], fn key ->
      Keyword.has_key?(opts, key) or provider_option_present?(opts, key)
    end)
  end

  defp provider_option_present?(opts, key) do
    case Keyword.get(opts, :provider_options, []) do
      provider_options when is_list(provider_options) ->
        Keyword.keyword?(provider_options) and Keyword.has_key?(provider_options, key)

      provider_options when is_map(provider_options) ->
        Map.has_key?(provider_options, key) or Map.has_key?(provider_options, Atom.to_string(key))

      _ ->
        false
    end
  end

  defp put_fallback_max_tokens_default(opts, options) do
    key = Keyword.get(options, :key, :max_tokens)
    fallback = Keyword.get(options, :fallback)

    if token_limit_present?(opts) or !is_integer(fallback) or fallback <= 0 do
      opts
    else
      Keyword.put(opts, key, fallback)
    end
  end

  defp model_output_limit(%LLMDB.Model{limits: limits}) when is_map(limits) do
    limits[:output] || limits["output"]
  end

  defp model_output_limit(%LLMDB.Model{}), do: nil

  defp normalize_stop_sequences(opts) do
    case Keyword.pop(opts, :stop_sequences) do
      {nil, rest} -> rest
      {sequences, rest} -> Keyword.put(rest, :stop, sequences)
    end
  end

  defp normalize_http_options_entry(opts) do
    case Keyword.fetch(opts, :http_options) do
      :error ->
        opts

      {:ok, nil} ->
        Keyword.delete(opts, :http_options)

      {:ok, map} when is_map(map) and not is_struct(map) ->
        Keyword.put(opts, :http_options, validate_http_entries!(Map.to_list(map)))

      {:ok, entries} ->
        validate_http_entries!(entries)
        opts
    end
  end

  defp validate_http_entries!(entries) do
    unless Keyword.keyword?(entries) do
      invalid_http_options!(":http_options must be a keyword list or map with atom keys")
    end

    Enum.each(entries, &validate_http_option!/1)
    entries
  end

  @unsupported_http_keys ~w(timeout request_steps response_steps error_steps steps
                             finch_request run_finch private into raw decode_body decode_json
                             retry_log_level retry_log redirect_trusted cache cache_dir)a

  defp validate_http_option!({:adapter, {module, _}}) when is_atom(module), do: :ok

  defp validate_http_option!({:adapter, fun}) when is_function(fun, 1) or is_function(fun, 3),
    do: :ok

  defp validate_http_option!({:retry, policy})
       when policy in [false, :safe_transient, :transient, :buffered, :stream, :codex] or
              is_function(policy, 1) or is_function(policy, 2),
       do: :ok

  defp validate_http_option!({:plug, _}) do
    invalid_http_options!(
      ":plug cannot intercept Finch requests. Use :http_options with an :adapter"
    )
  end

  defp validate_http_option!({:adapter, _}) do
    invalid_http_options!(
      ":adapter requires a function of arity 1 or 3, or a {module, argument} pair"
    )
  end

  defp validate_http_option!({:retry, _}) do
    invalid_http_options!("invalid :retry policy in :http_options")
  end

  defp validate_http_option!({key, _}) when key in @unsupported_http_keys do
    invalid_http_options!("unsupported :http_options key #{inspect(key)}")
  end

  defp validate_http_option!(_entry), do: :ok

  defp normalize_tools(opts) do
    case Keyword.get(opts, :tools) do
      tools when not is_list(tools) and not is_nil(tools) ->
        Keyword.put(opts, :tools, [tools])

      _ ->
        opts
    end
  end

  @doc false
  def normalize_stream_alias(opts) do
    case Keyword.pop(opts, :stream?) do
      {nil, rest} -> rest
      {value, rest} -> Keyword.put(rest, :stream, value)
    end
  end

  defp cached_schema_and_hoist_keys(provider_mod, operation) do
    bucket = schema_cache_bucket(operation)
    cache_key = {__MODULE__, :composed_schema, provider_mod, bucket}

    case :persistent_term.get(cache_key, :miss) do
      :miss ->
        check_provider_key_collisions!(provider_mod)
        schema = compose_schema_internal(base_schema_for_operation(bucket), provider_mod)
        hoist_keys = compute_hoist_keys(provider_mod, bucket)
        entry = {schema, hoist_keys}
        :persistent_term.put(cache_key, entry)
        entry

      entry ->
        entry
    end
  end

  defp schema_cache_bucket(:image), do: :image
  defp schema_cache_bucket(:video), do: :video
  defp schema_cache_bucket(:embedding), do: :embedding
  defp schema_cache_bucket(:rerank), do: :rerank
  defp schema_cache_bucket(_operation), do: :generation

  defp compute_hoist_keys(provider_mod, bucket) do
    if function_exported?(provider_mod, :provider_schema, 0) do
      provider_schema = provider_mod.provider_schema()
      Keyword.keys(provider_schema.schema) -- hoist_protected_keys(bucket)
    else
      []
    end
  end

  defp auto_hoist_provider_options([], opts), do: opts

  defp auto_hoist_provider_options(provider_keys, opts) do
    {provider_specific, rest} = Keyword.split(opts, provider_keys)

    if provider_specific == [] do
      opts
    else
      existing_provider_opts = Keyword.get(rest, :provider_options, [])
      merged_provider_opts = Keyword.merge(provider_specific, existing_provider_opts)
      Keyword.put(rest, :provider_options, merged_provider_opts)
    end
  end

  # Image options such as :response_format share a name with chat-only provider
  # options; on the image path they must stay top-level and validate against
  # the image schema instead of being hoisted into :provider_options.
  defp hoist_protected_keys(:image), do: Keyword.keys(ReqLLM.Images.schema().schema)
  defp hoist_protected_keys(_operation), do: []

  defp compose_schema_internal(base_schema, provider_mod) do
    if function_exported?(provider_mod, :provider_schema, 0) do
      provider_schema = provider_mod.provider_schema()

      updated_keys =
        Keyword.update!(base_schema.schema, :provider_options, fn opt ->
          Keyword.merge(opt,
            type: :keyword_list,
            keys: provider_schema.schema,
            default: []
          )
        end)

      NimbleOptions.new!(updated_keys)
    else
      base_schema
    end
  end

  defp flatten_options_for_advisories(opts) do
    case Keyword.pop(opts, :provider_options, []) do
      {provider_options, standard_options} when is_list(provider_options) ->
        if Keyword.keyword?(provider_options),
          do: Keyword.merge(standard_options, provider_options),
          else: standard_options

      {_provider_options, standard_options} ->
        standard_options
    end
  end

  @doc "Inspect the same callbacks without injecting execution defaults into diagnostics."
  def inspect_translation(plan, opts) do
    operation = if plan.operation == :object, do: :chat, else: plan.operation

    {translated, _, warnings, enforced} =
      translate(plan.provider_module, operation, plan.model, opts, plan, nil)

    true = Keyword.keyword?(translated) and Enum.all?(warnings, &is_binary/1)

    advisories =
      ReqLLM.Provider.Reasoning.advisories(plan.provider_module, plan.model, opts, translated)

    {translated, enforced, warnings ++ ReqLLM.Provider.Reasoning.messages(advisories)}
  end

  defp translate(provider, operation, model, opts, plan, schema) do
    {prevalidated, before_warnings, _} =
      callback(provider, :pre_validate_options, operation, model, opts, plan)

    {flat, provider_options} = validate_for_translation(prevalidated, schema)

    {translated, after_warnings, replaced?} =
      callback(provider, :translate_options, operation, model, flat, plan)

    warnings = before_warnings ++ after_warnings
    {translated, provider_options, warnings, if(replaced?, do: after_warnings, else: warnings)}
  end

  defp validate_for_translation(opts, nil) do
    true = Keyword.keyword?(opts)
    {opts, []}
  end

  defp validate_for_translation(opts, schema) do
    {provider_options, standard} =
      opts |> NimbleOptions.validate!(schema) |> Keyword.pop(:provider_options, [])

    {Keyword.merge(standard, provider_options), provider_options}
  end

  defp callback(provider, name, operation, model, opts, plan) do
    result =
      cond do
        plan && function_exported?(provider, :planned_options, 4) ->
          provider.planned_options(name, operation, plan, opts)

        function_exported?(provider, name, 3) ->
          apply(provider, name, [operation, model, opts])

        true ->
          opts
      end

    case result do
      {options, warnings} when is_list(warnings) -> {options, warnings, true}
      options -> {options, [], false}
    end
  end

  defp handle_warnings(
         opts,
         original_opts,
         callback_warnings,
         enforceable_warnings,
         reasoning_advisories
       ) do
    advisory_messages = ReqLLM.Provider.Reasoning.messages(reasoning_advisories)
    all_warnings = callback_warnings ++ advisory_messages

    if all_warnings == [] do
      opts
    else
      case Keyword.get(original_opts, :on_unsupported, :warn) do
        :warn ->
          log_warnings(all_warnings)

          opts

        :error ->
          if enforceable_warnings == [] do
            log_warnings(all_warnings)
            opts
          else
            reason = Enum.join(enforceable_warnings, "; ")
            raise ReqLLM.Error.Validation.Error.exception(reason: reason)
          end

        :ignore ->
          opts
      end
    end
  end

  defp log_warnings(warnings) do
    Enum.each(warnings, fn warning ->
      Logger.warning(warning)
    end)
  end

  defp validate_context(opts, original_opts) do
    case Keyword.get(original_opts, :context) do
      %ReqLLM.Context{} = ctx ->
        Keyword.put(opts, :context, ctx)

      nil ->
        opts

      other ->
        raise ReqLLM.Error.Invalid.Parameter.exception(
                parameter: "context must be ReqLLM.Context, got: #{inspect(other)}"
              )
    end
  end

  defp check_provider_key_collisions!(provider_mod) do
    if function_exported?(provider_mod, :provider_schema, 0) do
      provider_schema = provider_mod.provider_schema()
      validate_provider_schema_keys!(provider_mod.provider_id(), provider_schema.schema)
    end
  end

  defp enhance_validation_error(%NimbleOptions.ValidationError{} = error, provider_mod, opts) do
    enhanced_message = enhance_error_message(error.message, provider_mod, opts)
    %{error | message: enhanced_message}
  end

  defp enhance_error_message(message, provider_mod, opts) do
    cond do
      String.contains?(message, "unknown options") ->
        enhance_unknown_options_error(message, provider_mod, opts)

      String.contains?(message, "invalid value") ->
        enhance_invalid_value_error(message, provider_mod)

      true ->
        message
    end
  end

  defp enhance_unknown_options_error(message, provider_mod, opts) do
    unknown_keys = extract_unknown_keys_from_opts(opts)
    provider_suggestions = get_provider_option_suggestions(provider_mod, unknown_keys)

    output_related_keys = [:mode, :schema_name, :schema_description, :enum]
    has_output_options = Enum.any?(unknown_keys, &(&1 in output_related_keys))

    base_message = message

    base_message =
      if has_output_options do
        output_tip =
          "Tip: Use the :output option with a ReqLLM.Output descriptor. " <>
            "The legacy :mode, :schema_name, :schema_description, and :enum options are not supported. " <>
            "Example: output: ReqLLM.Output.array(Zoi.object(%{name: Zoi.string()}), name: \"people\")"

        base_message <> "\n\n" <> output_tip
      else
        base_message
      end

    if provider_suggestions == "" do
      base_message
    else
      base_message <> "\n\n" <> provider_suggestions
    end
  end

  defp enhance_invalid_value_error(message, _provider_mod) do
    message <>
      "\n\nTip: Check the documentation for valid parameter ranges and types. " <>
      "For provider-specific options, nest them under the :provider_options key."
  end

  defp extract_unknown_keys_from_opts(opts) do
    core_keys = all_generation_keys()
    user_keys = Keyword.keys(opts)
    user_keys -- (core_keys ++ @internal_keys)
  end

  defp get_provider_option_suggestions(provider_mod, unknown_keys) do
    if function_exported?(provider_mod, :provider_schema, 0) and unknown_keys != [] do
      provider_schema = provider_mod.provider_schema()
      provider_keys = Keyword.keys(provider_schema.schema)

      matching_keys = Enum.filter(unknown_keys, fn key -> key in provider_keys end)

      if matching_keys == [] do
        suggestions = suggest_similar_keys(unknown_keys, provider_keys)

        if suggestions == "" do
          ""
        else
          "Suggestion: Did you mean one of these provider-specific options? #{suggestions}\n" <>
            "Provider-specific options should be nested under :provider_options: [provider_options: [your_option: value]]"
        end
      else
        keys_str = matching_keys |> Enum.map_join(", ", &inspect/1)

        "Suggestion: The following options appear to be provider-specific and should be nested under :provider_options: #{keys_str}\n" <>
          "Example: [temperature: 0.7, provider_options: [#{keys_str |> String.replace(~r/[:,]/, "")} => value]]"
      end
    else
      ""
    end
  end

  defp suggest_similar_keys(unknown_keys, provider_keys) do
    suggestions =
      for unknown <- unknown_keys,
          provider <- provider_keys,
          similar?(unknown, provider) do
        "#{unknown} -> #{provider}"
      end

    if suggestions == [] do
      ""
    else
      Enum.join(suggestions, ", ")
    end
  end

  defp similar?(key1, key2) do
    str1 = Atom.to_string(key1)
    str2 = Atom.to_string(key2)

    String.jaro_distance(str1, str2) > 0.7
  end

  defp inject_base_url_from_registry(opts, model, provider_mod) do
    Keyword.put(opts, :base_url, effective_base_url(provider_mod, model, opts))
  end

  defp base_url_from_provider_metadata(provider) do
    case LLMDB.provider(provider) do
      {:ok, provider_data} ->
        if ignored_catalog_base_url?(provider, provider_data),
          do: nil,
          else: provider_data.base_url

      {:error, _} ->
        nil
    end
  end

  defp ignored_catalog_base_url?(provider, %{base_url: base_url}) do
    case ReqLLM.Provider.Declarations.first_party(
           provider,
           :resolved_ignored_catalog_base_url,
           0
         ) do
      {:ok, provider_module} -> provider_module.resolved_ignored_catalog_base_url() == base_url
      :error -> false
    end
  end

  defp base_url_from_application_config(provider_id) do
    config = Application.get_env(:req_llm, provider_id, [])
    config_value(config, :base_url)
  end

  defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)

  defp config_value(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp config_value(_config, _key), do: nil

  defp maybe_put_default(spec, {:ok, default}), do: Keyword.put(spec, :default, default)
  defp maybe_put_default(spec, :error), do: spec
end

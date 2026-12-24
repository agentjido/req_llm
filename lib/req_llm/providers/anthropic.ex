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

  import ReqLLM.Provider.Utils, only: [maybe_put: 3, ensure_parsed_body: 1]

  alias ReqLLM.Providers.Anthropic.Headers
  alias ReqLLM.Providers.Anthropic.OptionTranslation
  alias ReqLLM.Providers.Anthropic.Subscription

  require Logger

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

  @req_keys ~w(
    context operation text stream model provider_options
  )a

  @body_options ~w(
    temperature top_p stop_sequences thinking output_config
  )a

  # Canonical reasoning effort token budgets for Anthropic models
  # These values are used across all providers hosting Anthropic models
  @reasoning_budget_minimal 512
  @reasoning_budget_low 1_024
  @reasoning_budget_medium 2_048
  @reasoning_budget_high 4_096
  @reasoning_budget_xhigh 8_192

  @impl ReqLLM.Provider
  def refresh_oauth_credentials(credentials, opts) do
    ReqLLM.Providers.Anthropic.OAuth.refresh(credentials, opts)
  end

  @impl ReqLLM.Provider
  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         operation = Keyword.get(opts, :operation, :chat),
         {:ok, plan} <- ReqLLM.RequestPlan.build(model, operation, opts) do
      prepare_chat_request(plan, model, context, opts)
    end
  end

  @impl ReqLLM.Provider
  def prepare_request(:object, model_spec, prompt, opts) do
    prepare_object_request(nil, model_spec, prompt, opts)
  end

  @impl ReqLLM.Provider
  def prepare_request(operation, _model_spec, _input, _opts) do
    supported_operations = [:chat, :object]

    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(supported_operations)}"
     )}
  end

  @doc false
  @spec prepare_planned_request(ReqLLM.RequestPlan.t(), term()) ::
          {:ok, Req.Request.t()} | {:error, term()}
  def prepare_planned_request(%{operation: :chat} = plan, prompt) do
    opts = plan.options

    if Keyword.get(opts, :operation, :chat) == plan.operation do
      with {:ok, model} <- ReqLLM.model(plan.model) do
        prepare_planned_chat_request(plan, model, prompt, opts)
      end
    else
      prepare_request(plan.operation, plan.model, prompt, opts)
    end
  end

  def prepare_planned_request(%{operation: :object} = plan, prompt) do
    prepare_object_request(plan, plan.model, prompt, plan.options)
  end

  defp prepare_planned_chat_request(plan, model, prompt, opts) do
    with {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         {:ok, plan} <- ReqLLM.RequestPlan.build_resolved(plan, model, opts) do
      prepare_chat_request(plan, model, context, opts)
    end
  end

  defp prepare_object_request(plan, model_spec, prompt, opts) do
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)
    {:ok, model} = ReqLLM.model(model_spec)
    model_spec = if plan, do: model, else: model_spec

    with :ok <- validate_object_context(prompt),
         {:ok, opts} <- ReqLLM.Provider.Options.normalize_flat_provider_options(__MODULE__, opts) do
      case determine_output_mode(model, opts) do
        :json_schema ->
          prepare_json_schema_request(plan, model_spec, prompt, compiled_schema, opts)

        :tool_strict ->
          prepare_strict_tool_request(plan, model_spec, prompt, compiled_schema, opts)
      end
    end
  end

  defp prepare_object_chat_request(nil, model_spec, prompt, opts),
    do: prepare_request(:chat, model_spec, prompt, opts)

  defp prepare_object_chat_request(plan, model_spec, prompt, opts),
    do: prepare_planned_chat_request(plan, model_spec, prompt, opts)

  defp prepare_chat_request(plan, model, context, opts) do
    opts_with_context = Keyword.put(opts, :context, context)

    with {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :chat, model, opts_with_context) do
      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      req_keys = supported_provider_options() ++ @req_keys

      default_timeout =
        if Keyword.has_key?(processed_opts, :thinking) do
          Application.get_env(:req_llm, :thinking_timeout, 300_000)
        else
          Application.get_env(:req_llm, :receive_timeout, 120_000)
        end

      timeout = Keyword.get(processed_opts, :receive_timeout, default_timeout)

      base_url = Keyword.get(processed_opts, :base_url, base_url())

      request =
        Req.new(
          [
            base_url: base_url,
            url: request_path(plan),
            method: :post,
            receive_timeout: timeout
          ] ++ ReqLLM.Provider.Defaults.merge_finch_options(http_opts, pool_timeout: timeout)
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++ [model: get_api_model_id(model)]
        )
        |> attach(model, processed_opts)
        |> Req.Request.put_private(:req_llm_request_plan, ReqLLM.RequestPlan.metadata(plan))

      {:ok, request}
    end
  end

  defp prepare_json_schema_request(plan, model_spec, prompt, compiled_schema, opts) do
    json_schema = ReqLLM.Schema.to_json(compiled_schema.schema)

    json_schema =
      json_schema
      |> strip_constraints_recursive()
      |> enforce_strict_schema_requirements()

    output_format = %{type: "json_schema", schema: json_schema}

    opts_with_format =
      opts
      |> Keyword.update(
        :provider_options,
        [output_format: output_format],
        &Keyword.put(&1, :output_format, output_format)
      )
      |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, fallback: 4096)
      |> Keyword.put(:operation, :object)

    prepare_object_chat_request(plan, model_spec, prompt, opts_with_format)
  end

  defp validate_object_context(prompt) do
    with {:ok, context} <- ReqLLM.Context.normalize(prompt, []) do
      case last_non_system_message(context) do
        %{role: :assistant} ->
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter:
               "Anthropic generate_object/4 does not support contexts ending with an assistant message. Append a user message requesting the structured output."
           )}

        _message ->
          :ok
      end
    end
  end

  defp last_non_system_message(%ReqLLM.Context{messages: messages}) do
    messages
    |> Enum.reject(&(&1.role == :system))
    |> List.last()
  end

  @spec prepare_strict_tool_request(
          ReqLLM.RequestPlan.t() | nil,
          LLMDB.Model.t() | String.t(),
          any(),
          any(),
          keyword()
        ) ::
          {:ok, Req.Request.t()} | {:error, any()}
  defp prepare_strict_tool_request(plan, model_spec, prompt, compiled_schema, opts) do
    schema =
      compiled_schema.schema
      |> ReqLLM.Schema.to_json()
      |> strip_constraints_recursive()
      |> enforce_strict_schema_requirements()

    case ReqLLM.Tool.new(
           name: "structured_output",
           description: "Generate structured output matching the provided schema",
           parameter_schema: schema,
           strict: true,
           callback: fn _args -> {:ok, "structured output generated"} end
         ) do
      {:ok, structured_output_tool} ->
        opts_with_tool =
          opts
          |> Keyword.update(:tools, [structured_output_tool], &[structured_output_tool | &1])
          |> Keyword.put(:tool_choice, %{type: "tool", name: "structured_output"})
          |> ReqLLM.Provider.Options.put_model_max_tokens_default(model_spec, fallback: 4096)
          |> Keyword.put(:operation, :object)

        prepare_object_chat_request(plan, model_spec, prompt, opts_with_tool)

      {:error, _} = error ->
        error
    end
  end

  @impl ReqLLM.Provider
  def attach(request, model, user_opts) do
    # Validate provider compatibility
    if model.provider != :anthropic do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    credential = Headers.resolve_credential(model, user_opts)
    extra_option_keys = ReqLLM.Provider.Defaults.extra_option_keys(__MODULE__)

    request
    |> Req.Request.register_options(extra_option_keys ++ [:anthropic_version, :anthropic_beta])
    |> Req.Request.put_header("content-type", "application/json")
    |> Headers.put_auth_headers(credential)
    |> Headers.put_subscription_headers(credential, user_opts)
    |> Headers.put_subscription_beta_param(credential, user_opts)
    |> Req.Request.put_header("anthropic-version", Headers.get_anthropic_version(user_opts))
    |> Req.Request.put_private(:req_llm_model, model)
    |> Req.Request.put_private(
      :req_llm_claude_subscription?,
      Headers.claude_subscription?(credential, user_opts)
    )
    |> Headers.put_beta_header(user_opts, credential)
    |> Req.Request.merge_options(
      ReqLLM.Provider.Defaults.finch_option(request) ++
        [model: get_api_model_id(model)] ++ user_opts
    )
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> Req.Request.prepend_request_steps(llm_encode_body: &encode_body/1)
    |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
    |> Req.Request.put_private(:req_llm_model, model)
  end

  @impl ReqLLM.Provider
  def encode_body(request) do
    context = request.options[:context]
    model_name = request.options[:model]
    opts = request.options
    operation = request.options[:operation] || :chat

    model =
      Req.Request.get_private(request, :req_llm_model) ||
        %{
          id: model_name,
          model: model_name,
          provider: :anthropic,
          provider_model_id: nil
        }

    context = ReqLLM.ToolCallIdCompat.apply_context(__MODULE__, operation, model, context, opts)

    body =
      context
      |> build_request_body(model_name, opts)
      |> Subscription.shape_subscription_body(request)

    request
    |> put_in([Access.key!(:options), :json], ReqLLM.Schema.apply_property_ordering(body))
  end

  @impl ReqLLM.Provider
  def decode_response({request, response}) do
    case response.status do
      status when status in 200..299 ->
        decode_success_response(request, response)

      status ->
        decode_error_response(request, response, status)
    end
  end

  @impl ReqLLM.Provider
  def extract_usage(body, _model) when is_map(body) do
    case body do
      %{"usage" => usage} ->
        usage = maybe_add_anthropic_tool_usage(usage)
        {:ok, usage}

      _ ->
        {:error, :no_usage_found}
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  defp maybe_add_anthropic_tool_usage(usage) when is_map(usage) do
    server_tool_use = Map.get(usage, "server_tool_use", %{})

    web_search = Map.get(server_tool_use, "web_search_requests")

    web_fetch = Map.get(server_tool_use, "web_fetch_requests")

    tool_search = Map.get(server_tool_use, "tool_search_requests")

    usage
    |> maybe_put_tool_usage(:web_search, web_search)
    |> maybe_put_tool_usage(:web_fetch, web_fetch)
    |> maybe_put_tool_usage(:tool_search, tool_search)
  end

  defp maybe_add_anthropic_tool_usage(usage), do: usage

  # ========================================================================
  # Shared Request Building Helpers (used by both Req and Finch paths)
  # ========================================================================

  defp build_request_body(context, model_name, opts) do
    # Use Anthropic-specific context encoding
    body_data = ReqLLM.Providers.Anthropic.Context.encode_request(context, %{model: model_name})

    # Ensure max_tokens is always present (required by Anthropic)
    max_tokens =
      case get_option(opts, :max_tokens) do
        nil -> default_max_tokens(model_name)
        v -> v
      end

    body_data
    |> add_basic_options(opts)
    |> maybe_put(:stream, get_option(opts, :stream))
    |> Map.put(:max_tokens, max_tokens)
    |> maybe_add_tools(opts)
    |> maybe_apply_prompt_caching(opts)
    |> maybe_add_output_format(opts)
  end

  defp build_request_url(opts, credential, path) do
    base_url = get_option(opts, :base_url, base_url())
    Headers.add_subscription_beta_query("#{base_url}#{path}", credential)
  end

  # ========================================================================

  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, _finch_name) do
    attach_messages_stream(nil, model, context, opts)
  end

  @doc false
  @spec attach_planned_stream(ReqLLM.RequestPlan.t(), ReqLLM.Context.t(), keyword(), atom()) ::
          {:ok, Finch.Request.t()} | {:error, term()}
  def attach_planned_stream(plan, context, opts, _finch_name) do
    attach_messages_stream(plan, plan.model, context, opts)
  end

  defp attach_messages_stream(plan, model, context, opts) do
    operation = opts[:operation] || :chat

    with {:ok, plan} <- ReqLLM.RequestPlan.confirm_stream(plan, model, operation, opts) do
      translated_opts =
        ReqLLM.Provider.Options.process_stream!(
          __MODULE__,
          operation,
          model,
          context,
          opts
        )

      default_timeout =
        if Keyword.has_key?(translated_opts, :thinking) do
          Application.get_env(:req_llm, :thinking_timeout, 300_000)
        else
          Application.get_env(:req_llm, :receive_timeout, 120_000)
        end

      translated_opts = Keyword.put_new(translated_opts, :receive_timeout, default_timeout)

      base_url = ReqLLM.Provider.Options.effective_base_url(__MODULE__, model, translated_opts)
      translated_opts = Keyword.put(translated_opts, :base_url, base_url)

      credential = Headers.resolve_credential(model, translated_opts)
      headers = Headers.build_request_headers(translated_opts, credential)
      streaming_headers = [{"Accept", "text/event-stream"} | headers]

      beta_headers =
        Headers.build_beta_headers(Keyword.put(translated_opts, :context, context), credential)

      custom_headers =
        ReqLLM.Provider.Utils.extract_custom_headers(translated_opts[:req_http_options])

      all_headers = streaming_headers ++ beta_headers ++ custom_headers

      context =
        ReqLLM.ToolCallIdCompat.apply_context(
          __MODULE__,
          operation,
          model,
          context,
          translated_opts
        )

      body =
        context
        |> build_request_body(get_api_model_id(model), translated_opts ++ [stream: true])
        |> Subscription.shape_subscription_body({credential, translated_opts})

      url =
        build_request_url(
          translated_opts,
          {credential, translated_opts},
          request_path(plan)
        )

      encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()

      finch_request =
        :post
        |> Finch.build(url, all_headers, encoded)
        |> Finch.Request.put_private(:req_llm_request_plan, ReqLLM.RequestPlan.metadata(plan))

      {:ok, finch_request}
    end
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Anthropic stream request: #{inspect(error)}"
       )}
  end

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

  @doc false
  @spec path() :: String.t()
  def path, do: "/v1/messages"

  defp request_path(%ReqLLM.RequestPlan{
         surface: :anthropic_messages,
         api_module: __MODULE__
       }),
       do: path()

  defp request_path(%ReqLLM.RequestPlan{model: model}) do
    raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
  end

  @impl ReqLLM.Provider
  def translate_options(operation, model, opts) do
    adaptive? = ReqLLM.ModelHelpers.adaptive_thinking_required?(model)
    drop_sampling? = adaptive? or OptionTranslation.model_extra(model, [:temperature]) == false

    translated_opts =
      opts
      |> OptionTranslation.translate_stop_parameter()
      |> OptionTranslation.translate_reasoning_effort(model, adaptive?)
      |> OptionTranslation.normalize_thinking_for_model(model, adaptive?)
      |> OptionTranslation.disable_thinking_for_forced_tool_choice(operation)
      |> OptionTranslation.remove_model_unsupported_parameters(drop_sampling?)
      |> OptionTranslation.remove_conflicting_sampling_params()
      |> OptionTranslation.translate_unsupported_parameters()

    warnings =
      OptionTranslation.thinking_off_warnings(opts, model, adaptive?) ++
        OptionTranslation.sampling_parameter_warnings(
          opts,
          translated_opts,
          model,
          drop_sampling?
        )

    {translated_opts, warnings}
  end

  @impl ReqLLM.Provider
  def tool_call_id_policy(_operation, _model, _opts) do
    %{
      mode: :sanitize,
      invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
      enforce_turn_boundary: true
    }
  end

  # Private implementation functions

  @doc false
  @spec has_prompt_caching?(keyword() | map()) :: boolean()
  def has_prompt_caching?(opts) do
    get_option(opts, :anthropic_prompt_cache, false) == true
  end

  @doc false
  @spec cache_control_meta(keyword() | map()) :: %{
          required(:type) => String.t(),
          optional(:ttl) => term()
        }
  def cache_control_meta(opts) do
    case get_option(opts, :anthropic_prompt_cache_ttl) do
      nil -> %{type: "ephemeral"}
      ttl -> %{type: "ephemeral", ttl: ttl}
    end
  end

  @doc false
  @spec maybe_apply_prompt_caching(map(), keyword() | map()) :: map()
  def maybe_apply_prompt_caching(body, opts) do
    if has_prompt_caching?(opts) do
      cache_meta = cache_control_meta(opts)

      body
      |> maybe_cache_tools(cache_meta)
      |> maybe_cache_system(cache_meta)
      |> maybe_cache_message(cache_meta, opts)
    else
      body
    end
  end

  # The breakpoint goes on the last tool that loads into context. Deferred
  # tools (`defer_loading: true`) never enter the cached prefix, and the API
  # rejects a deferred tool that carries `cache_control`.
  defp maybe_cache_tools(body, cache_meta) do
    case Map.get(body, :tools) do
      tools when is_list(tools) and tools != [] ->
        case Enum.find_index(Enum.reverse(tools), &(not deferred_tool?(&1))) do
          nil ->
            body

          from_end ->
            index = length(tools) - 1 - from_end

            Map.put(
              body,
              :tools,
              List.update_at(tools, index, &put_cache_control(&1, cache_meta))
            )
        end

      _ ->
        body
    end
  end

  defp deferred_tool?(tool),
    do: Map.get(tool, :defer_loading) == true or Map.get(tool, "defer_loading") == true

  defp put_cache_control(tool, cache_meta) do
    if Map.has_key?(tool, :cache_control) or Map.has_key?(tool, "cache_control"),
      do: tool,
      else: Map.put(tool, :cache_control, cache_meta)
  end

  defp maybe_cache_system(body, cache_meta) do
    case Map.get(body, :system) do
      system when is_binary(system) ->
        content_block = %{
          type: "text",
          text: system,
          cache_control: cache_meta
        }

        Map.put(body, :system, [content_block])

      system when is_list(system) and system != [] ->
        updated_system =
          system
          |> Enum.reverse()
          |> case do
            [last | rest] ->
              updated_last =
                if Map.has_key?(last, :cache_control) or Map.has_key?(last, "cache_control") do
                  last
                else
                  Map.put(last, :cache_control, cache_meta)
                end

              Enum.reverse([updated_last | rest])

            [] ->
              []
          end

        Map.put(body, :system, updated_system)

      _ ->
        body
    end
  end

  defp maybe_cache_message(body, cache_meta, opts) do
    case get_option(opts, :anthropic_cache_messages, false) do
      false ->
        body

      true ->
        # true is alias for -1 (last message)
        do_cache_message_at(body, cache_meta, -1)

      offset when is_integer(offset) ->
        do_cache_message_at(body, cache_meta, offset)

      _ ->
        body
    end
  end

  defp do_cache_message_at(body, cache_meta, offset) do
    # Handle nil explicitly (Map.get default only applies when key is absent)
    messages = Map.get(body, :messages, []) || []
    len = length(messages)

    # Standard negative indexing: -1 = last, -2 = second-to-last, etc.
    # Non-negative: 0 = first, 1 = second, etc.
    index = if offset < 0, do: len + offset, else: offset

    # Bounds check - silently return unchanged if out of bounds
    if index < 0 or index >= len do
      body
    else
      {before, [target | after_list]} = Enum.split(messages, index)
      updated = add_cache_to_message_content(target, cache_meta)
      Map.put(body, :messages, before ++ [updated | after_list])
    end
  end

  defp add_cache_to_message_content(msg, cache_meta) do
    content = Map.get(msg, :content)

    updated_content =
      case content do
        # String content - convert to content block with cache_control
        text when is_binary(text) ->
          [%{type: "text", text: text, cache_control: cache_meta}]

        # List content - add cache_control to last block
        blocks when is_list(blocks) and blocks != [] ->
          blocks
          |> Enum.reverse()
          |> case do
            [last | rest] ->
              updated_last =
                if Map.has_key?(last, :cache_control) or Map.has_key?(last, "cache_control") do
                  last
                else
                  Map.put(last, :cache_control, cache_meta)
                end

              Enum.reverse([updated_last | rest])

            [] ->
              []
          end

        # Expected empty cases - return as-is
        nil ->
          nil

        [] ->
          []

        # Unexpected type - log and return as-is
        other ->
          Logger.debug(
            "Unexpected content type for message cache_control injection: #{inspect(other)}"
          )

          other
      end

    # Preserve key type (atom or string)
    if Map.has_key?(msg, :content) do
      Map.put(msg, :content, updated_content)
    else
      Map.put(msg, "content", updated_content)
    end
  end

  defp add_basic_options(body, request_options) do
    body =
      Enum.reduce(@body_options, body, fn key, acc ->
        maybe_put(acc, key, request_options[key])
      end)

    # Handle Anthropic-specific parameters with proper names
    body
    |> maybe_put(:top_k, request_options[:anthropic_top_k])
    |> maybe_put(:metadata, request_options[:anthropic_metadata])
  end

  defp maybe_add_tools(body, options) do
    tools = get_option(options, :tools, [])
    provider_opts = get_option(options, :provider_options, [])

    # Check for server tools in both top-level options and provider_options
    web_search_config =
      get_option(options, :web_search) || get_option(provider_opts, :web_search)

    web_fetch_config =
      get_option(options, :web_fetch) || get_option(provider_opts, :web_fetch)

    tool_search_config =
      get_option(options, :tool_search) || get_option(provider_opts, :tool_search)

    # Build the tools list
    formatted_tools =
      if is_list(tools) and tools != [],
        do: Enum.map(tools, &tool_to_anthropic_format/1),
        else: []

    server_tools =
      [
        if(is_map(web_search_config), do: build_web_search_tool(web_search_config)),
        if(is_map(web_fetch_config), do: build_web_fetch_tool(web_fetch_config))
      ]
      |> Enum.reject(&is_nil/1)

    # The search tool leads the list, as in Anthropic's reference requests;
    # deferred function tools follow and are expanded by the API on demand.
    search_tools =
      if is_map(tool_search_config), do: [build_tool_search_tool(tool_search_config)], else: []

    all_tools = search_tools ++ formatted_tools ++ server_tools

    case all_tools do
      [] ->
        body

      tools_list ->
        body = Map.put(body, :tools, tools_list)

        case get_option(options, :tool_choice) do
          nil -> body
          choice -> Map.put(body, :tool_choice, normalize_tool_choice(choice))
        end
    end
  end

  @doc false
  @spec normalize_tool_choice(
          :auto
          | :required
          | :none
          | String.t()
          | {:tool, String.t()}
          | map()
        ) :: map()
  def normalize_tool_choice(:auto), do: %{type: "auto"}
  def normalize_tool_choice(:required), do: %{type: "any"}
  def normalize_tool_choice(:none), do: %{type: "none"}
  def normalize_tool_choice("auto"), do: %{type: "auto"}
  def normalize_tool_choice("required"), do: %{type: "any"}
  def normalize_tool_choice("none"), do: %{type: "none"}
  def normalize_tool_choice({:tool, name}) when is_binary(name), do: %{type: "tool", name: name}
  def normalize_tool_choice(%{type: _} = choice), do: choice
  def normalize_tool_choice(%{"type" => _} = choice), do: choice

  @doc false
  @spec get_option(keyword() | map(), atom(), term()) :: term()
  def get_option(options, key, default \\ nil)

  def get_option(options, key, default) when is_list(options) do
    Keyword.get(options, key, default)
  end

  def get_option(options, key, default) when is_map(options) do
    Map.get(options, key, default)
  end

  @doc """
  Convert a ReqLLM.Tool to Anthropic's tool format.

  This is made public so that Bedrock and Vertex formatters can reuse it.
  """
  @spec tool_to_anthropic_format(ReqLLM.Tool.t() | map()) :: map()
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

  # Builds a web search tool definition for Anthropic API.
  #
  # ## Parameters
  #   * `config` - Map with optional keys:
  #     * `:max_uses` - Integer limiting the number of searches per request
  #     * `:allowed_domains` - List of domains to include in results
  #     * `:blocked_domains` - List of domains to exclude from results
  #     * `:user_location` - Map with keys: type, city, region, country, timezone
  defp build_web_search_tool(config) when is_map(config) do
    base_tool = %{
      type: "web_search_20250305",
      name: "web_search"
    }

    # Add optional parameters if present (handle both atom and string keys)
    base_tool
    |> maybe_put_server_tool_opt(:max_uses, get_server_tool_opt(config, :max_uses))
    |> maybe_put_server_tool_opt(
      :allowed_domains,
      get_server_tool_opt(config, :allowed_domains)
    )
    |> maybe_put_server_tool_opt(
      :blocked_domains,
      get_server_tool_opt(config, :blocked_domains)
    )
    |> maybe_put_server_tool_opt(:user_location, get_server_tool_opt(config, :user_location))
  end

  # Builds a web fetch tool definition for Anthropic API.
  #
  # ## Parameters
  #   * `config` - Map with optional keys:
  #     * `:max_uses` - Integer limiting the number of fetches per request
  #     * `:allowed_domains` - List of domains to include
  #     * `:blocked_domains` - List of domains to exclude
  #     * `:max_content_tokens` - Maximum content length in tokens
  #     * `:citations` - Map with `:enabled` boolean
  @doc false
  @spec build_tool_search_tool(map()) :: %{type: String.t(), name: String.t()}
  def build_tool_search_tool(config) when is_map(config) do
    case Map.get(config, :variant, :bm25) do
      :bm25 -> %{type: "tool_search_tool_bm25_20251119", name: "tool_search_tool_bm25"}
      :regex -> %{type: "tool_search_tool_regex_20251119", name: "tool_search_tool_regex"}
    end
  end

  defp build_web_fetch_tool(config) when is_map(config) do
    base_tool = %{
      type: "web_fetch_20260209",
      name: "web_fetch"
    }

    base_tool
    |> maybe_put_server_tool_opt(:max_uses, get_server_tool_opt(config, :max_uses))
    |> maybe_put_server_tool_opt(
      :allowed_domains,
      get_server_tool_opt(config, :allowed_domains)
    )
    |> maybe_put_server_tool_opt(
      :blocked_domains,
      get_server_tool_opt(config, :blocked_domains)
    )
    |> maybe_put_server_tool_opt(
      :max_content_tokens,
      get_server_tool_opt(config, :max_content_tokens)
    )
    |> maybe_put_server_tool_opt(:citations, get_server_tool_opt(config, :citations))
  end

  defp get_server_tool_opt(config, key) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp maybe_put_server_tool_opt(tool, _key, nil), do: tool
  defp maybe_put_server_tool_opt(tool, key, value), do: Map.put(tool, key, value)

  defp maybe_put_tool_usage(usage, tool, count) when is_number(count) and count > 0 do
    tool_usage = Map.get(usage, :tool_usage, %{})
    updated_tool_usage = Map.merge(tool_usage, ReqLLM.Usage.Tool.build(tool, count))
    Map.put(usage, :tool_usage, updated_tool_usage)
  end

  defp maybe_put_tool_usage(usage, _tool, _count), do: usage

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
  @spec map_reasoning_effort_to_budget(atom() | String.t()) :: pos_integer() | nil
  def map_reasoning_effort_to_budget(effort) do
    case ReqLLM.Provider.Reasoning.normalize_effort(effort) do
      :none -> nil
      :minimal -> @reasoning_budget_minimal
      :low -> @reasoning_budget_low
      :medium -> @reasoning_budget_medium
      :high -> @reasoning_budget_high
      effort when effort in [:xhigh, :max] -> @reasoning_budget_xhigh
      _ -> @reasoning_budget_medium
    end
  end

  defp decode_success_response(req, resp) do
    operation = req.options[:operation]

    case operation do
      _ ->
        decode_anthropic_response(req, resp, operation)
    end
  end

  defp decode_error_response(req, resp, status) do
    reason =
      try do
        case Jason.decode(resp.body) do
          {:ok, %{"error" => %{"message" => message}}} -> message
          {:ok, %{"error" => %{"type" => error_type}}} -> "#{error_type}"
          _ -> "Anthropic API error"
        end
      rescue
        _ -> "Anthropic API error"
      end

    err =
      ReqLLM.Error.API.Response.exception(
        reason: reason,
        status: status,
        response_body: resp.body
      )

    {req, err}
  end

  defp decode_anthropic_response(req, resp, operation) do
    model_name = req.options[:model]

    # Handle case where model_name might be nil
    model =
      case model_name do
        nil ->
          case req.private[:req_llm_model] do
            %LLMDB.Model{} = stored_model -> stored_model
            _ -> %LLMDB.Model{id: "unknown", provider: :anthropic}
          end

        model_name when is_binary(model_name) ->
          %LLMDB.Model{id: model_name, provider: :anthropic}
      end

    is_streaming = req.options[:stream] == true

    if is_streaming do
      decode_streaming_response(req, resp, model_name)
    else
      decode_non_streaming_response(req, resp, model, operation)
    end
  end

  defp decode_streaming_response(req, resp, model_name) do
    # Similar structure to defaults but use Anthropic-specific stream handling
    {stream, provider_meta} =
      case resp.body do
        %Stream{} = existing_stream ->
          {existing_stream, %{}}

        _ ->
          # Real-time streaming - use the stream created by Stream step
          # The request has already been initiated by the initial Req.request call
          # We just need to return the configured stream, not make another request
          real_time_stream = Req.Request.get_private(req, :real_time_stream, [])

          {real_time_stream, %{}}
      end

    response = %ReqLLM.Response{
      id: "stream-#{System.unique_integer([:positive])}",
      model: model_name,
      context: req.options[:context] || %ReqLLM.Context{messages: []},
      message: nil,
      stream?: true,
      stream: stream,
      usage: %{
        input_tokens: 0,
        output_tokens: 0,
        total_tokens: 0,
        cached_tokens: 0,
        reasoning_tokens: 0
      },
      finish_reason: nil,
      provider_meta: provider_meta
    }

    {req, %{resp | body: response}}
  end

  defp decode_non_streaming_response(req, resp, model, operation) do
    body = ensure_parsed_body(resp.body)
    {:ok, response} = ReqLLM.Providers.Anthropic.Response.decode_response(body, model)

    final_response =
      case operation do
        :object ->
          extract_and_set_object(response, req.options)

        _ ->
          response
      end

    merged_response = merge_response_with_context(req, final_response)
    {req, %{resp | body: merged_response}}
  end

  defp extract_and_set_object(response, opts) do
    provider_opts = normalize_provider_opts(opts)
    output_format = get_output_format(provider_opts)

    extracted_object =
      if is_map(output_format) and output_format[:type] == "json_schema" do
        # JSON Schema mode: parse text content
        case response.message do
          %ReqLLM.Message{content: content} ->
            text_content =
              Enum.find(content, fn
                %ReqLLM.Message.ContentPart{type: :text} -> true
                _ -> false
              end)

            case text_content do
              %ReqLLM.Message.ContentPart{text: text} ->
                case ReqLLM.JSON.decode(text, opts) do
                  {:ok, json} -> json
                  _ -> find_structured_output(response, opts)
                end

              _ ->
                find_structured_output(response, opts)
            end

          _ ->
            find_structured_output(response, opts)
        end
      else
        find_structured_output(response, opts)
      end

    %{response | object: extracted_object}
  end

  defp normalize_provider_opts(opts) when is_list(opts) do
    Keyword.get(opts, :provider_options, [])
  end

  defp normalize_provider_opts(opts) when is_map(opts) do
    provider_opts = Map.get(opts, :provider_options, [])

    cond do
      Keyword.keyword?(provider_opts) -> provider_opts
      is_map(provider_opts) -> Map.to_list(provider_opts)
      true -> provider_opts
    end
  end

  defp get_output_format(provider_opts) when is_list(provider_opts) do
    Keyword.get(provider_opts, :output_format)
  end

  defp get_output_format(provider_opts) when is_map(provider_opts) do
    provider_opts[:output_format]
  end

  defp find_structured_output(response, opts) do
    response
    |> ReqLLM.Response.tool_calls()
    |> ReqLLM.ToolCall.find_args("structured_output", opts)
  end

  defp merge_response_with_context(req, response) do
    context = req.options[:context] || %ReqLLM.Context{messages: []}
    ReqLLM.Context.merge_response(context, response)
  end

  defp default_max_tokens(_model_name), do: 1024

  defp get_api_model_id(%LLMDB.Model{provider_model_id: api_id}) when not is_nil(api_id),
    do: api_id

  defp get_api_model_id(%LLMDB.Model{id: id}), do: id

  @doc false
  @spec determine_output_mode(LLMDB.Model.t(), keyword()) :: :json_schema | :tool_strict
  def determine_output_mode(_model, opts) do
    case ReqLLM.Providers.Anthropic.AdapterHelpers.structured_output_mode(opts) do
      mode when mode in [:json_schema, :tool_strict] ->
        mode

      _ ->
        if opts[:compiled_schema][:allow_tool_calls] || not has_other_tools?(opts) do
          :json_schema
        else
          :tool_strict
        end
    end
  end

  @doc false
  @spec has_other_tools?(keyword()) :: boolean()
  def has_other_tools?(opts) do
    tools = Keyword.get(opts, :tools, [])
    Enum.any?(tools, &(ReqLLM.MapAccess.get(&1, :name) != "structured_output"))
  end

  defp enforce_strict_schema_requirements(
         %{"type" => "object", "properties" => properties} = schema
       ) do
    all_property_names = Map.keys(properties)

    schema
    |> Map.put("required", all_property_names)
    |> Map.put("additionalProperties", false)
  end

  defp enforce_strict_schema_requirements(schema), do: schema

  defp strip_constraints_recursive(schema) when is_map(schema) do
    schema
    |> Map.drop(["minimum", "maximum", "minLength", "maxLength", "minItems", "maxItems"])
    |> Map.new(fn
      {"properties", props} when is_map(props) ->
        {"properties", Map.new(props, fn {k, v} -> {k, strip_constraints_recursive(v)} end)}

      {"items", items} when is_map(items) ->
        {"items", strip_constraints_recursive(items)}

      {k, v} when is_map(v) ->
        {k, strip_constraints_recursive(v)}

      {k, v} ->
        {k, v}
    end)
  end

  defp strip_constraints_recursive(value), do: value

  defp maybe_add_output_format(body, opts) do
    provider_opts = get_option(opts, :provider_options, [])

    output_format =
      get_option(opts, :output_format) || get_option(provider_opts, :output_format)

    case output_format do
      nil ->
        body

      format ->
        Map.update(body, :output_config, %{format: format}, fn
          config when is_list(config) -> config |> Map.new() |> Map.put(:format, format)
          config -> Map.put(config, :format, format)
        end)
    end
  end
end

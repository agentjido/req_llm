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
  - `google_thinking_level` - Set the thinking level for Gemini 3 and later.
    Gemini Helium (`gemini-helium`) supports `:minimal`, `:low`, `:medium`, `:high`, and `:xhigh`.
    Gemini 4 Hydrogen supports the same levels except `:minimal`.
    Do not combine this option with `google_thinking_budget`.
  - `cached_content` - Reference to cached content for 90% cost savings (see Context Caching below)
  - `google_cache_control` - Use `%{mode: "OFF"}` to disable cache writes for one request.
    Google can still read cached prefixes. Set this option on each applicable turn,
    including follow-up requests with `previous_interaction_id`. The `store` option
    controls conversation storage separately.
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
  alias ReqLLM.Providers.Google.JsonArrayStream
  alias ReqLLM.Providers.Google.ModelCapabilities
  alias ReqLLM.Providers.Google.RequestEncoding
  alias ReqLLM.Providers.Google.RequestOptions
  alias ReqLLM.Providers.Google.ResponseDecoding
  alias ReqLLM.Providers.Google.ToolHistory
  alias ReqLLM.Providers.Google.Usage

  use ReqLLM.Provider,
    id: :google,
    default_base_url: "https://generativelanguage.googleapis.com/v1beta",
    default_env_key: "GOOGLE_API_KEY"

  import ReqLLM.Provider.Utils,
    only: [sanitize_url: 1]

  require Logger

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
    google_cache_control: [
      type: {:map, {:or, [:atom, :string]}, :string},
      doc:
        "Use `%{mode: \"OFF\"}` to disable cache writes for one request and allow cache reads. ReqLLM sends `cacheControl` to generateContent and streamGenerateContent, and `cache_control` with mode `off` to Interactions. Omit the option to use the provider default."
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

  defp effective_base_url(processed_opts) do
    base_url = Keyword.get(processed_opts, :base_url)

    if base_url == default_base_url() or base_url == "https://generativelanguage.googleapis.com" do
      case RequestOptions.resolve_api_version(processed_opts) do
        "v1" ->
          "https://generativelanguage.googleapis.com/v1"

        "v1beta" ->
          "https://generativelanguage.googleapis.com/v1beta"

        nil ->
          "https://generativelanguage.googleapis.com/v1beta"
      end
    else
      base_url || "https://generativelanguage.googleapis.com/v1beta"
    end
  end

  @doc false
  @spec validate_no_prefill(LLMDB.Model.t(), ReqLLM.Context.t()) :: :ok | {:error, struct()}
  def validate_no_prefill(model, %ReqLLM.Context{messages: messages}) do
    if prefill_forbidden?(model) do
      last_message =
        Enum.reduce(messages, nil, fn message, last ->
          if message.role != :system and nonempty_gemini_message?(message),
            do: message,
            else: last
        end)

      case last_message do
        %{role: :assistant} ->
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter:
               "This Gemini model does not support contexts ending with a non-empty assistant message (prefill). Append a user message or a tool result before requesting a response."
           )}

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp prefill_forbidden?(model) do
    model_id =
      if model.provider == :google_vertex,
        do: model.provider_model_id || model.id,
        else: model.id

    if String.starts_with?(ModelCapabilities.google_model_name(model_id), "gemini-") do
      ModelCapabilities.modern_gemini_parameters?(model_id)
    else
      ModelCapabilities.modern_gemini_parameters?(model.family) or
        ModelCapabilities.modern_gemini_parameters?(
          ModelCapabilities.get_nested(model.extra, [:family])
        )
    end
  end

  defp nonempty_gemini_message?(%{role: :tool}), do: true

  defp nonempty_gemini_message?(message) do
    List.wrap(message.tool_calls) != [] or
      Enum.any?(List.wrap(message.reasoning_details), fn
        %ReqLLM.Message.ReasoningDetails{provider: :google, text: text, signature: signature} ->
          text not in [nil, ""] or signature not in [nil, ""]

        _ ->
          false
      end) or Enum.any?(message.content, &nonempty_gemini_part?/1)
  end

  defp nonempty_gemini_part?(%ReqLLM.Message.ContentPart{type: :text, text: text}),
    do: is_binary(text) and String.trim(text) != ""

  defp nonempty_gemini_part?(%ReqLLM.Message.ContentPart{type: type})
       when type in [:image, :image_url, :video_url, :file],
       do: true

  defp nonempty_gemini_part?(_), do: false

  @doc """
  Custom prepare_request for chat operations to use Google's specific endpoints.

  Uses Google's :generateContent and :streamGenerateContent endpoints instead
  of the standard OpenAI /chat/completions endpoint.
  """
  @impl ReqLLM.Provider
  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
      case mode do
        :interactions ->
          prepare_interactions_request(:chat, model, context, opts)

        :generate_content ->
          prepare_generate_content_chat(model, context, opts)
      end
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- RequestOptions.reject_object_tools_before_gemini_3(model, opts) do
      case mode do
        :interactions ->
          with {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
            prepare_interactions_request(:object, model, context, opts)
          end

        :generate_content ->
          prepare_generate_content_object(model, prompt, opts)
      end
    end
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    opts_normalized =
      case Keyword.pop(opts, :dimensions) do
        {nil, rest} ->
          rest

        {dimensions_value, rest} ->
          provider_options = Keyword.get(rest, :provider_options, [])
          updated_provider_options = Keyword.put(provider_options, :dimensions, dimensions_value)
          Keyword.put(rest, :provider_options, updated_provider_options)
      end

    with :ok <- RequestOptions.reject_interactions_for_operation(:embedding, opts_normalized),
         {:ok, model} <- ReqLLM.model(model_spec),
         opts_with_text = Keyword.merge(opts_normalized, text: text, operation: :embedding),
         {:ok, processed_opts0} <-
           ReqLLM.Provider.Options.process(__MODULE__, :embedding, model, opts_with_text),
         :ok <- RequestOptions.validate_version_feature_compat(processed_opts0) do
      processed_opts =
        Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      endpoint =
        if is_list(text),
          do: ":batchEmbedContents",
          else: ":embedContent"

      req_keys =
        __MODULE__.supported_provider_options() ++
          [:context, :operation, :text, :stream, :model, :provider_options]

      timeout =
        Keyword.get(
          processed_opts,
          :receive_timeout,
          Application.get_env(:req_llm, :receive_timeout, 30_000)
        )

      request =
        Req.new(
          [
            url: "/models/#{model.id}#{endpoint}",
            method: :post,
            receive_timeout: timeout
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: processed_opts[:base_url]
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(:image, model_spec, prompt, opts) do
    with :ok <- RequestOptions.reject_interactions_for_operation(:image, opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_image_n(model, opts),
         {:ok, context} <- image_context(prompt, opts),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts0} <-
           ReqLLM.Provider.Options.process(__MODULE__, :image, model, opts_with_context),
         :ok <- RequestOptions.validate_version_feature_compat(processed_opts0) do
      processed_opts =
        Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

      processed_opts =
        Keyword.put(processed_opts, :image_n_provided, Keyword.has_key?(opts, :n))

      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      timeout =
        Keyword.get(
          processed_opts,
          :receive_timeout,
          Application.get_env(:req_llm, :image_receive_timeout, 120_000)
        )

      req_keys =
        __MODULE__.supported_provider_options() ++
          [
            :context,
            :operation,
            :model,
            :n,
            :size,
            :aspect_ratio,
            :output_format,
            :response_format,
            :quality,
            :style,
            :seed,
            :negative_prompt,
            :user,
            :provider_options,
            :base_url,
            :image_n_provided
          ]

      request =
        Req.new(
          [
            url: "/models/#{model.id}#{google_image_endpoint(model)}",
            method: :post,
            receive_timeout: timeout
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              operation: :image,
              model: model.id,
              context: context,
              base_url: processed_opts[:base_url]
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, opts} <- ReqLLM.Provider.Options.normalize_flat_provider_options(__MODULE__, opts),
         {:ok, endpoint} <- ReqLLM.Evaluation.Execution.endpoint(model, base_url(), opts),
         :ok <- validate_decisions_protocol(model, opts),
         {:ok, api_key, _source} <- ReqLLM.Keys.get(model, opts),
         contract = Map.merge(model.execution.evaluate, endpoint),
         {:ok, request} <-
           ReqLLM.Evaluation.Protocol.prepare_request(
             model,
             input,
             opts,
             contract,
             {"x-goog-api-key", api_key}
           ) do
      request =
        if use_header_auth?(opts) do
          request
        else
          request
          |> Req.Request.delete_header("x-goog-api-key")
          |> Req.Request.merge_options(params: [key: api_key])
        end

      {:ok, request}
    else
      {:error, message} when is_binary(message) ->
        {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}

      {:error, _} = error ->
        error
    end
  end

  # Delegate all other operations to defaults (which will return appropriate errors)
  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  defp prepare_interactions_request(:chat, model, context, opts) do
    opts_with_context = Keyword.put(opts, :context, context)

    with {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :chat, model, opts_with_context) do
      InteractionsAPI.prepare_request(:chat, model, context, opts, processed_opts)
    end
  end

  defp prepare_interactions_request(:object, model, context, opts) do
    opts_with_context =
      opts
      |> Keyword.put(:context, context)
      |> Keyword.put(:operation, :object)

    with {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :object, model, opts_with_context) do
      InteractionsAPI.prepare_request(:object, model, context, opts, processed_opts)
    end
  end

  defp prepare_generate_content_chat(model, context, opts) do
    with :ok <- validate_no_prefill(model, context),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts0} <-
           ReqLLM.Provider.Options.process(__MODULE__, :chat, model, opts_with_context),
         :ok <- RequestOptions.validate_version_feature_compat(processed_opts0) do
      processed_opts =
        Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

      http_opts = Keyword.get(processed_opts, :req_http_options, [])

      endpoint =
        if processed_opts[:stream], do: ":streamGenerateContent", else: ":generateContent"

      req_keys =
        __MODULE__.supported_provider_options() ++
          [:context, :operation, :text, :stream, :model, :provider_options, :tools, :tool_choice]

      base_params = if processed_opts[:stream], do: [alt: "sse"], else: []

      timeout =
        Keyword.get(
          processed_opts,
          :receive_timeout,
          Application.get_env(:req_llm, :receive_timeout, 30_000)
        )

      request =
        Req.new(
          [
            url: "/models/#{model.id}#{endpoint}",
            method: :post,
            params: base_params,
            receive_timeout: timeout
          ] ++ http_opts
        )
        |> Req.Request.register_options(req_keys)
        |> Req.Request.merge_options(
          Keyword.take(processed_opts, req_keys) ++
            [
              model: model.id,
              base_url: processed_opts[:base_url]
            ]
        )
        |> attach(model, processed_opts)

      {:ok, request}
    end
  end

  defp prepare_generate_content_object(model, prompt, opts) do
    with :ok <- RequestOptions.reject_object_tools_before_gemini_3(model, opts),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         :ok <- validate_no_prefill(model, context) do
      opts_with_tokens =
        ReqLLM.Provider.Options.put_model_max_tokens_default(opts, model, fallback: 4096)

      opts_with_tokens =
        case Keyword.get(opts_with_tokens, :max_tokens) do
          tokens when is_integer(tokens) and tokens < 200 ->
            Keyword.put(opts_with_tokens, :max_tokens, 200)

          _tokens ->
            opts_with_tokens
        end

      opts_with_context =
        opts_with_tokens
        |> Keyword.put(:context, context)
        |> Keyword.put(:operation, :object)

      case ReqLLM.Provider.Options.process(__MODULE__, :object, model, opts_with_context) do
        {:ok, processed_opts0} ->
          with :ok <- RequestOptions.validate_version_feature_compat(processed_opts0) do
            processed_opts =
              Keyword.put(processed_opts0, :base_url, effective_base_url(processed_opts0))

            http_opts = Keyword.get(processed_opts, :req_http_options, [])

            endpoint =
              if processed_opts[:stream], do: ":streamGenerateContent", else: ":generateContent"

            req_keys =
              __MODULE__.supported_provider_options() ++
                [
                  :context,
                  :operation,
                  :compiled_schema,
                  :text,
                  :stream,
                  :model,
                  :provider_options,
                  :tools,
                  :tool_choice
                ]

            base_params = if processed_opts[:stream], do: [alt: "sse"], else: []

            timeout =
              Keyword.get(
                processed_opts,
                :receive_timeout,
                Application.get_env(:req_llm, :receive_timeout, 30_000)
              )

            request =
              Req.new(
                [
                  url: "/models/#{model.id}#{endpoint}",
                  method: :post,
                  params: base_params,
                  receive_timeout: timeout
                ] ++ http_opts
              )
              |> Req.Request.register_options(req_keys)
              |> Req.Request.merge_options(
                Keyword.take(processed_opts, req_keys) ++
                  [
                    model: model.id,
                    base_url: processed_opts[:base_url]
                  ]
              )
              |> attach(model, processed_opts)

            {:ok, request}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["google_decisions"]

  defp validate_decisions_protocol(model, opts) do
    if model.execution.evaluate.wire_protocol == "google_decisions" and
         RequestOptions.resolve_api_version(opts) in [nil, "v1beta"] do
      :ok
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: "Gemini evaluation requires the google_decisions protocol and v1beta API"
       )}
    end
  end

  defp image_context(prompt, opts) do
    case Keyword.get(opts, :context) do
      %ReqLLM.Context{} = context -> {:ok, context}
      _ -> ReqLLM.Context.normalize(prompt, opts)
    end
  end

  defp validate_image_n(%LLMDB.Model{} = model, opts) do
    if Keyword.has_key?(opts, :n) and image_n_forbidden?(model) do
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "n is not supported for gemini-2.5-flash-image or gemini-3-pro-image-preview; specify the image count in the prompt"
       )}
    else
      :ok
    end
  end

  defp image_n_forbidden?(%LLMDB.Model{provider: :google, id: id}) do
    id in ["gemini-2.5-flash-image", "gemini-3-pro-image-preview"]
  end

  defp image_n_forbidden?(_), do: false

  defp google_image_endpoint(%LLMDB.Model{id: id}) do
    if RequestEncoding.imagen_model_id?(id), do: ":predict", else: ":generateContent"
  end

  defp encode_body_step(request) do
    encode_body(request)
  rescue
    error in ReqLLM.Error.Invalid.Parameter -> Req.Request.halt(request, error)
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
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    api_key = ReqLLM.Keys.get!(model, user_opts)

    req_opts = ReqLLM.Provider.Defaults.filter_req_opts(user_opts)

    auth_opts = if use_header_auth?(user_opts), do: [], else: [params: [key: api_key]]

    extra_option_keys =
      [
        :model,
        :compiled_schema,
        :temperature,
        :max_tokens,
        :app_referer,
        :app_title,
        :fixture,
        :tools,
        :tool_choice,
        :tool_call_id_compat,
        :n,
        :prompt,
        :size,
        :aspect_ratio,
        :output_format,
        :response_format,
        :json_repair,
        :quality,
        :style,
        :negative_prompt,
        :top_p,
        :top_k,
        :frequency_penalty,
        :presence_penalty,
        :seed,
        :stop,
        :user,
        :system_prompt,
        :reasoning_effort,
        :reasoning_token_budget,
        :telemetry_original_opts,
        :stream,
        :provider_options,
        :dimensions,
        :encoding_format,
        :google_api_type,
        :capture_generated_media,
        :interactions_resume_id
      ] ++
        __MODULE__.supported_provider_options()

    request
    |> Req.Request.register_options(extra_option_keys)
    |> Req.Request.merge_options(
      ReqLLM.Provider.Defaults.finch_option(request) ++
        [model: model.id] ++ auth_opts ++ req_opts
    )
    |> Req.Request.put_headers(
      if use_header_auth?(user_opts), do: [{"x-goog-api-key", api_key}], else: []
    )
    |> ReqLLM.Step.Error.attach()
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> Req.Request.prepend_request_steps(llm_encode_body: &encode_body_step/1)
    |> Req.Request.append_response_steps(llm_decode_response: &__MODULE__.decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
  end

  @impl ReqLLM.Provider
  def extract_usage(%ReqLLM.Response{usage: usage}, _model) when is_map(usage), do: {:ok, usage}

  def extract_usage(body, model) when is_map(body) do
    case body do
      %{"usageMetadata" => usage_metadata} ->
        usage = Usage.normalize_google_usage(usage_metadata)
        tool_usage = Usage.google_tool_usage(body, model)
        image_usage = Usage.google_image_usage(body)

        usage =
          usage
          |> Map.put(:tool_usage, tool_usage)
          |> Usage.maybe_put_image_usage(image_usage)

        {:ok, usage}

      %{"usage" => _} ->
        if InteractionsAPI.interactions_usage_body?(body) do
          InteractionsAPI.extract_usage(body, model)
        else
          Usage.extract_fallback_image_usage(body)
        end

      _ ->
        Usage.extract_fallback_image_usage(body)
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
          {keyword(), [String.t()]}
  def pre_validate_options(operation, model, opts) do
    RequestOptions.validate_gemini_options!(operation, model, opts)
    {raw_provider_opts, rest} = Keyword.pop(opts, :provider_options, [])
    provider_opts = RequestOptions.normalize_provider_opts_to_keyword(raw_provider_opts)

    {effort, provider_opts} = Keyword.pop(provider_opts, :reasoning_effort)

    provider_opts =
      provider_opts
      |> RequestOptions.normalize_response_modalities()
      |> RequestOptions.normalize_url_context()

    use_thinking_level? =
      ModelCapabilities.gemini_3_or_later?(model) or InteractionsAPI.interactions_mode?(opts)

    has_budget? =
      Keyword.get(rest, :reasoning_token_budget) != nil or
        Keyword.get(rest, :google_thinking_budget) != nil or
        Keyword.get(provider_opts, :google_thinking_budget) != nil or
        Keyword.get(provider_opts, :reasoning_token_budget) != nil

    has_level? =
      Keyword.get(rest, :google_thinking_level) != nil or
        Keyword.get(provider_opts, :google_thinking_level) != nil

    provider_opts =
      case {effort, use_thinking_level?} do
        {nil, _} ->
          provider_opts

        {_effort_value, true} when has_budget? or has_level? ->
          provider_opts

        {effort_value, true} ->
          level = ModelCapabilities.translate_reasoning_effort_to_level(effort_value, model)
          Keyword.put(provider_opts, :google_thinking_level, level)

        {effort_value, false} ->
          budget = ModelCapabilities.translate_reasoning_effort_to_budget(effort_value, model)

          case Keyword.fetch(provider_opts, :google_thinking_budget) do
            {:ok, existing} when is_integer(existing) and existing > 0 ->
              provider_opts

            {:ok, 0} ->
              Keyword.put(provider_opts, :google_thinking_budget, budget)

            :error ->
              Keyword.put(provider_opts, :google_thinking_budget, budget)
          end
      end

    {Keyword.put(rest, :provider_options, provider_opts), []}
  end

  @impl ReqLLM.Provider
  def translate_options(:image, _model, opts) do
    opts =
      case {Keyword.get(opts, :aspect_ratio), Keyword.get(opts, :size)} do
        {ratio, _} when is_binary(ratio) and ratio != "" ->
          opts

        {nil, {w, h}} when is_integer(w) and is_integer(h) ->
          Keyword.put(opts, :aspect_ratio, infer_aspect_ratio(w, h))

        {nil, size_str} when is_binary(size_str) ->
          case parse_size(size_str) do
            {:ok, {w, h}} -> Keyword.put(opts, :aspect_ratio, infer_aspect_ratio(w, h))
            :error -> opts
          end

        _ ->
          opts
      end

    ReqLLM.Images.drop_openai_only_options(opts, "Google")
  end

  def translate_options(operation, model, opts) do
    RequestOptions.validate_gemini_options!(operation, model, opts)
    {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)
    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)

    use_thinking_level? =
      ModelCapabilities.gemini_3_or_later?(model) or InteractionsAPI.interactions_mode?(opts)

    opts =
      cond do
        reasoning_budget ->
          Keyword.put(opts, :google_thinking_budget, reasoning_budget)

        reasoning_effort && use_thinking_level? && Keyword.has_key?(opts, :google_thinking_budget) ->
          opts

        reasoning_effort && use_thinking_level? && Keyword.has_key?(opts, :google_thinking_level) ->
          opts

        reasoning_effort && use_thinking_level? ->
          level = ModelCapabilities.translate_reasoning_effort_to_level(reasoning_effort, model)
          Keyword.put(opts, :google_thinking_level, level)

        reasoning_effort ->
          budget = ModelCapabilities.translate_reasoning_effort_to_budget(reasoning_effort, nil)
          Keyword.put(opts, :google_thinking_budget, budget)

        true ->
          opts
      end

    case Keyword.pop(opts, :stream?) do
      {nil, rest} ->
        {rest, []}

      {stream_value, rest} ->
        {Keyword.put(rest, :stream, stream_value), []}
    end
  end

  # Req pipeline steps
  @impl ReqLLM.Provider
  def encode_body(request) do
    if interactions_request?(request) do
      InteractionsAPI.encode_body(request)
    else
      opts_list = Enum.to_list(request.options)

      RequestOptions.validate_gemini_options!(
        request.options[:operation] || :chat,
        request.options[:model],
        opts_list
      )

      body =
        case request.options[:operation] do
          :embedding ->
            RequestEncoding.encode_embedding_body(request)

          :image ->
            RequestEncoding.encode_image_body(request)

          :object ->
            RequestEncoding.encode_object_body(request)

          _ ->
            RequestEncoding.encode_chat_body(request)
        end

      request
      |> put_in([Access.key!(:options), :json], body)
    end
  end

  defp parse_size(size) when is_binary(size) do
    case String.split(size, "x") do
      [w, h] ->
        with {w_i, ""} <- Integer.parse(w),
             {h_i, ""} <- Integer.parse(h),
             true <- w_i > 0 and h_i > 0 do
          {:ok, {w_i, h_i}}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp infer_aspect_ratio(w, h) when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    gcd = Integer.gcd(w, h)
    "#{div(w, gcd)}:#{div(h, gcd)}"
  end

  @doc false
  @spec validate_interactions_gemini_options!(
          ReqLLM.Provider.operation(),
          LLMDB.Model.t(),
          keyword()
        ) :: :ok | nil
  def validate_interactions_gemini_options!(operation, model, opts) do
    RequestOptions.validate_gemini_options!(operation, model, opts)
  end

  @doc false
  @spec supports_sampling?(LLMDB.Model.t()) :: boolean()
  def supports_sampling?(%LLMDB.Model{} = model),
    do: not ModelCapabilities.modern_gemini_parameters?(model)

  @doc false
  @spec supports_xhigh_thinking?(term()) :: boolean()
  def supports_xhigh_thinking?(%LLMDB.Model{} = model) do
    case ModelCapabilities.supported_thinking_levels(model) do
      [] -> not ModelCapabilities.known_pre_gemini_4?(model)
      levels -> :xhigh in levels
    end
  end

  def supports_xhigh_thinking?(model_id) when is_binary(model_id) and model_id != "" do
    case ModelCapabilities.known_thinking_levels(model_id) do
      nil -> not ModelCapabilities.known_pre_gemini_4?(model_id)
      levels -> :xhigh in levels
    end
  end

  def supports_xhigh_thinking?(_), do: false

  @impl ReqLLM.Provider
  def decode_response({req, resp}) do
    if interactions_request?(req) do
      InteractionsAPI.decode_response({req, resp})
    else
      ResponseDecoding.decode_generate_content_response({req, resp})
    end
  end

  defp interactions_request?(%Req.Request{} = req) do
    case req.options[:google_api_type] do
      :interactions ->
        true

      :generate_content ->
        false

      _ ->
        opts_list = Enum.to_list(req.options)

        req.options[:operation] in [:chat, :object, nil] and
          InteractionsAPI.interactions_mode?(opts_list)
    end
  end

  defp build_request_headers(_model, _opts), do: [{"Content-Type", "application/json"}]

  defp build_request_url(model_name, opts) do
    base_url = Keyword.fetch!(opts, :base_url)

    if use_header_auth?(opts) do
      "#{base_url}/models/#{model_name}:streamGenerateContent?alt=sse"
    else
      api_key = ReqLLM.Keys.get!(opts[:model_struct] || opts[:model], opts)
      "#{base_url}/models/#{model_name}:streamGenerateContent?key=#{api_key}&alt=sse"
    end
  end

  defp use_header_auth?(opts) do
    provider_options = Keyword.get(opts, :provider_options, [])
    Keyword.get(provider_options, :google_auth_header, true)
  end

  defp maybe_add_auth_header(headers, opts) do
    if use_header_auth?(opts) do
      api_key = ReqLLM.Keys.get!(opts[:model_struct] || opts[:model], opts)
      [{"x-goog-api-key", api_key} | headers]
    else
      headers
    end
  end

  defp build_request_body(model, context, opts) do
    operation = Keyword.get(opts, :operation, :chat)
    compiled_schema = Keyword.get(opts, :compiled_schema)

    base_options =
      [
        model: model.id,
        context: context,
        stream: true,
        operation: operation
      ]
      |> then(fn opts ->
        if compiled_schema, do: Keyword.put(opts, :compiled_schema, compiled_schema), else: opts
      end)

    all_options = Keyword.merge(base_options, Keyword.delete(opts, :finch_name))

    temp_request =
      Req.new(method: :post, url: URI.parse("https://example.com/temp"))
      |> Map.put(:options, Map.new(all_options))

    request_with_json = encode_body(temp_request)
    json_body = request_with_json.options[:json] || %{}
    Jason.encode_to_iodata!(json_body)
  end

  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, finch_name) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         :ok <- RequestOptions.reject_object_tools_if_object(model, opts) do
      case mode do
        :interactions ->
          InteractionsAPI.attach_stream(model, context, opts, finch_name)

        :generate_content ->
          with :ok <- validate_no_prefill(model, context) do
            do_attach_stream(model, context, opts)
          end
      end
    end
  rescue
    error in [ReqLLM.Error.Invalid.Parameter] ->
      {:error, error}

    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason:
           "Failed to build Google stream request: #{InteractionsAPI.redact_api_key(inspect(error))}"
       )}
  end

  defp do_attach_stream(model, context, opts) do
    require Logger

    Logger.debug("Google attach_stream - model: #{inspect(model)}")

    req_only_keys = [
      :params,
      :model,
      :base_url,
      :finch_name,
      :fixture,
      :retry,
      :max_retries,
      :retry_log_level,
      :google_api_type,
      :interactions_resume_id
    ]

    {req_opts, user_opts} = Keyword.split(opts, req_only_keys)

    operation = Keyword.get(user_opts, :operation, :chat)

    processed_opts0 =
      ReqLLM.Provider.Options.process_stream!(
        __MODULE__,
        operation,
        model,
        context,
        user_opts
      )

    with :ok <- RequestOptions.validate_version_feature_compat(processed_opts0) do
      require Logger

      Logger.debug(
        "Google attach_stream - processed_opts0[:base_url]: #{inspect(processed_opts0[:base_url])}, api_version: #{inspect(RequestOptions.resolve_api_version(processed_opts0))}"
      )

      computed_base_url = effective_base_url(processed_opts0)
      processed_opts = Keyword.put(processed_opts0, :base_url, computed_base_url)

      base_url = Keyword.get(req_opts, :base_url, processed_opts[:base_url])

      Logger.debug(
        "Google attach_stream - computed_base_url: #{inspect(computed_base_url)}, req_opts[:base_url]: #{inspect(req_opts[:base_url])}, final base_url: #{inspect(base_url)}"
      )

      opts_with_base = Keyword.merge(processed_opts, base_url: base_url, model_struct: model)

      base_headers =
        build_request_headers(model, opts_with_base) ++ [{"Accept", "text/event-stream"}]

      headers_with_auth = maybe_add_auth_header(base_headers, opts_with_base)
      custom_headers = ReqLLM.Provider.Utils.extract_custom_headers(opts[:req_http_options])
      headers = headers_with_auth ++ custom_headers
      url = build_request_url(model.id, opts_with_base)
      body = build_request_body(model, context, processed_opts)

      Logger.debug("Google attach_stream URL: #{inspect(sanitize_url(url))}")

      finch_request = Finch.build(:post, url, headers, body)
      {:ok, finch_request}
    end
  end

  @impl ReqLLM.Provider
  def parse_stream_protocol(chunk, {:json_array, %{buffer: _buffer} = state}) do
    JsonArrayStream.parse_json_array_protocol(chunk, state)
  end

  def parse_stream_protocol(chunk, {:json_array, buffer}) when is_binary(buffer) do
    JsonArrayStream.parse_json_array_protocol(chunk, %{buffer: buffer, started?: true})
  end

  def parse_stream_protocol(chunk, state) do
    if JsonArrayStream.json_array_protocol_start?(chunk, state) do
      state
      |> JsonArrayStream.json_array_buffer()
      |> Kernel.<>(chunk)
      |> JsonArrayStream.parse_json_array_protocol()
    else
      ReqLLM.Provider.parse_stream_protocol(chunk, state)
    end
  end

  @impl ReqLLM.Provider
  def init_stream_state(model) do
    if ModelCapabilities.gemini_3_or_later?(model), do: []
  end

  @doc false
  def init_stream_state(model, opts) when is_list(opts) do
    cond do
      InteractionsAPI.interactions_mode?(opts) ->
        InteractionsAPI.init_stream_state(model, opts)

      opts[:capture_generated_media] == true ->
        {:generated_media, init_stream_state(model), ReqLLM.Response.MediaCapture.new(opts)}

      true ->
        init_stream_state(model)
    end
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, %{__api__: :interactions} = state) do
    InteractionsAPI.decode_stream_event(event, model, state)
  end

  def decode_stream_event(%{event: "done"}, _model, state), do: {[], state}
  def decode_stream_event(%{data: "[DONE]"}, _model, state), do: {[], state}

  def decode_stream_event(event, model, {:generated_media, state, capture}) do
    {chunks, state} = decode_stream_event(event, model, state)
    parts = ResponseDecoding.first_candidate_parts(Map.get(event, :data, event))
    ReqLLM.Providers.Google.GeneratedMedia.stream(parts, chunks, state, capture)
  end

  def decode_stream_event(event, model, nil) do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stream_event(event, model, InteractionsAPI.init_stream_state(model))
    else
      {decode_stream_event(event, model), nil}
    end
  end

  def decode_stream_event(event, model, []) do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stream_event(event, model, InteractionsAPI.init_stream_state(model))
    else
      decode_generate_content_stream_event(event, model, [])
    end
  end

  def decode_stream_event(event, model, reversed_parts) do
    decode_generate_content_stream_event(event, model, reversed_parts)
  end

  defp decode_generate_content_stream_event(event, model, reversed_parts) do
    data =
      case event do
        %{data: data} -> data
        data -> data
      end

    {decode_stream_event(event, model),
     Enum.reverse(ResponseDecoding.first_candidate_parts(data), reversed_parts)}
  end

  @impl ReqLLM.Provider
  def flush_stream_state(model, {:generated_media, state, _capture}),
    do: flush_stream_state(model, state)

  def flush_stream_state(_model, nil), do: {[], nil}

  def flush_stream_state(model, %{__api__: :interactions} = state) do
    InteractionsAPI.flush_stream_state(model, state)
  end

  def flush_stream_state(_model, reversed_parts) do
    case ToolHistory.replay_parts(reversed_parts) do
      nil -> {[], []}
      parts -> {[ReqLLM.StreamChunk.meta(%{google_tool_history: Enum.reverse(parts)})], []}
    end
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model) do
    if InteractionsAPI.stream_event?(event) do
      InteractionsAPI.decode_stateless_stream_event(event, model)
    else
      case event do
        %{data: data} when is_map(data) -> ResponseDecoding.decode_google_event(data, model)
        data when is_map(data) -> ResponseDecoding.decode_google_event(data, model)
        _ -> []
      end
    end
  end

  @impl ReqLLM.Provider
  def credential_missing?(%ReqLLM.Error.Invalid.Parameter{parameter: param}) do
    String.contains?(param, ":api_key") and
      String.contains?(param, "GOOGLE_API_KEY")
  end

  def credential_missing?(_), do: false
end

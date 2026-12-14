defmodule ReqLLM.Provider do
  @moduledoc """
  Behavior for LLM provider implementations.

  Providers implement this behavior to handle model-specific request preparation,
  body construction, response decoding, and optional streaming/usage extraction on
  top of `ReqLLM.HTTP.Request` and `ReqLLM.HTTP.Response`.

  ## Provider Responsibilities

  - **Request Preparation**: Configure operation-specific buffered or streaming
    `%ReqLLM.HTTP.Request{}` structs via `prepare_request/4`
  - **Body Construction**: Build provider JSON body maps via `build_body/4` (optional)
  - **Response Parsing**: Decode `%ReqLLM.HTTP.Response{}` into `ReqLLM.Response` or
    operation outputs via `decode_response/2`
  - **Usage Extraction**: Parse usage/cost data via `extract_usage/2` (optional)
  - **Streaming Configuration**: Decode protocol events via `decode_stream_event/2,3`
    or provide WebSocket / in-process streams

  ## Implementation Pattern

  Providers `use ReqLLM.Provider` (which includes `ReqLLM.Provider.Defaults`)
  and override only the callbacks needed for custom wire formats or auth.

  ## Examples

      defmodule MyProvider do
        use ReqLLM.Provider,
          id: :myprovider,
          default_base_url: "https://api.example.com/v1",
          default_env_key: "MYPROVIDER_API_KEY"

        @impl ReqLLM.Provider
        def prepare_request(operation, model, input, opts) do
          body = build_body(operation, model, input, opts)

          {:ok,
           ReqLLM.HTTP.Request.new(
             method: :post,
             base_url: base_url(),
             url: "/chat/completions",
             headers: [{"authorization", "Bearer " <> ReqLLM.Keys.get!(model, opts)}],
             json: body,
             private: %{model: model, operation: operation, context: input}
           )}
        end

        @impl ReqLLM.Provider
        def decode_response(request, response) do
          ReqLLM.Provider.Defaults.default_decode_response(request, response)
        end
      end

  """

  @type operation :: :chat | :embed | :moderate | atom()

  @doc """
  Prepares a new `ReqLLM.HTTP.Request` for a specific operation type.

  Handles both buffered requests and streaming requests (when `opts[:stream] == true`).

  ## Parameters

    * `operation` - The type of operation (`:chat`, `:object`, `:embedding`, etc.)
    * `model` - The `LLMDB.Model` struct or model identifier
    * `data` - Operation-specific data (context/messages for chat, text for embed, etc.)
    * `opts` - Processed options including `:stream`, `:http_options`, etc.

  ## Returns

    * `{:ok, ReqLLM.HTTP.Request.t()}` - Configured HTTP request
    * `{:error, Exception.t()}` - Configuration error (using Splode exception types)
  """
  @callback prepare_request(
              operation(),
              LLMDB.Model.t() | term(),
              term(),
              keyword()
            ) :: {:ok, ReqLLM.HTTP.Request.t()} | {:error, Exception.t()}

  @doc """
  Builds the JSON request body map for `operation`, `model`, `input`, and `opts` (optional).
  """
  @callback build_body(operation(), LLMDB.Model.t(), term(), keyword()) ::
              map() | {:ok, map()} | {:error, Exception.t()}

  @doc """
  Decodes a provider `ReqLLM.HTTP.Response` for a prepared `ReqLLM.HTTP.Request`.
  """
  @callback decode_response(ReqLLM.HTTP.Request.t(), ReqLLM.HTTP.Response.t()) ::
              {:ok, term()} | {:error, Exception.t()}

  @doc """
  Extracts usage/cost metadata from response body (optional).

  This callback is called by the usage pipeline if the provider module
  exports this function. It allows custom usage extraction beyond the
  standard formats.

  ## Parameters

    * `body` - The response body (typically a map)
    * `model` - The `LLMDB.Model` struct (may be nil)

  ## Returns

    * `{:ok, map()}` - Usage metadata map with keys like `:input`, `:output`
    * `{:error, term()}` - Extraction error

  """
  @callback extract_usage(term(), LLMDB.Model.t() | nil) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Normalizes a model ID for metadata lookup (optional).

  This callback allows providers to normalize model identifiers before looking up
  metadata in the provider's model registry. Useful when providers have multiple
  aliases or formats for the same underlying model (e.g., regional inference profiles).

  ## Parameters

    * `model_id` - The model identifier string to normalize

  ## Returns

    * `String.t()` - The normalized model ID for metadata lookup

  ## Examples

      # AWS Bedrock inference profiles - strip region prefix for metadata lookup
      def normalize_model_id("us.anthropic.claude-3-sonnet"), do: "anthropic.claude-3-sonnet"
      def normalize_model_id("eu.meta.llama-3"), do: "meta.llama-3"
      def normalize_model_id(model_id), do: model_id

  If this callback is not implemented, the model ID is used as-is for metadata lookup.
  """
  @callback normalize_model_id(String.t()) :: String.t()

  @doc """
  Translates canonical options to provider-specific parameters (optional).

  This callback allows providers to modify option keys and values before
  they are sent to the API. Useful for handling parameter name differences
  and model-specific restrictions.

  ## Parameters

    * `operation` - The operation type (:chat, :embed, etc.)
    * `model` - The `LLMDB.Model` struct
    * `opts` - Canonical options after validation

  ## Returns

    * `{translated_opts, warnings}` - Tuple of translated options and warning messages

  ## Examples

      # OpenAI o1 models need max_completion_tokens instead of max_tokens
      def translate_options(:chat, %Model{model: <<"o1", _::binary>>}, opts) do
        {opts, warnings} = translate_max_tokens(opts)
        {opts, warnings}
      end

      # Drop unsupported parameters with warnings
      def translate_options(:chat, %Model{model: <<"o1", _::binary>>}, opts) do
        results = [
          translate_rename(opts, :max_tokens, :max_completion_tokens),
          translate_drop(opts, :temperature, "OpenAI o1 models do not support :temperature")
        ]
        translate_combine_warnings(results)
      end

  """
  @callback translate_options(operation(), LLMDB.Model.t(), keyword()) ::
              {keyword(), [String.t()]}

  @doc """
  Normalizes a generated-token default before option validation (optional).

  This callback applies only to limits that ReqLLM adds from model metadata or a
  framework fallback. Explicit user limits do not pass through this callback.
  """
  @callback normalize_max_tokens_default(operation(), LLMDB.Model.t(), pos_integer()) ::
              pos_integer()

  @doc """
  Returns tool call ID compatibility policy for this provider (optional).

  Providers can enforce tool call ID constraints when a context built on one
  provider is sent to a different provider.
  """
  @callback tool_call_id_policy(operation(), LLMDB.Model.t() | map(), keyword() | map()) ::
              map() | keyword()

  @doc """
  Returns the default environment variable name for API authentication.

  This callback provides the fallback environment variable name when the
  provider metadata doesn't specify one. Generated automatically by the
  DSL if `default_env_key` is provided. Use `:llmdb` for providers with one
  catalog API key and a conventional `PROVIDER_API_KEY` fallback.

  ## Returns

    * `String.t()` - Environment variable name (e.g., "ANTHROPIC_API_KEY")

  """
  @callback default_env_key() :: String.t()

  @doc """
  Returns the provider key used inside oauth/auth JSON files.

  This is optional and defaults to the provider atom as a string.
  """
  @callback oauth_provider_id() :: String.t()

  @doc """
  Refreshes provider OAuth credentials loaded from an oauth/auth JSON file.

  Returns a map that includes updated `access`, `refresh`, and `expires` fields.
  """
  @callback refresh_oauth_credentials(map(), keyword()) ::
              {:ok, map()} | {:error, String.t()}

  @doc """
  Decode provider streaming event to list of StreamChunk structs for streaming responses.

  This is called by ReqLLM.StreamServer during real-time streaming to convert
  provider-specific streaming events into canonical StreamChunk structures. For terminal
  events (like "[DONE]"), providers should return metadata chunks with usage
  information and finish reasons.

  Different providers use different streaming protocols:
  - **OpenAI, Anthropic, Google**: Server-Sent Events (SSE) - `event` is typically `%{data: ...}`
  - **AWS Bedrock**: AWS EventStream (binary) - `event` is the decoded JSON payload

  ## Parameters

    * `event` - The streaming event data (typically a map)
    * `model` - The `LLMDB.Model` struct

  ## Returns

    * `[ReqLLM.StreamChunk.t()]` - List of decoded stream chunks (may be empty)

  ## Terminal Metadata

  For terminal streaming events, providers should return metadata chunks:

      # Final usage and completion metadata
      ReqLLM.StreamChunk.meta(%{
        usage: %{input_tokens: 10, output_tokens: 25},
        finish_reason: :stop,
        terminal?: true
      })

  ## Examples

      def decode_stream_event(%{data: %{"choices" => [%{"delta" => delta}]}}, _model) do
        case delta do
          %{"content" => content} when content != "" ->
            [ReqLLM.StreamChunk.text(content)]
          _ ->
            []
        end
      end

      # Handle terminal [DONE] event
      def decode_stream_event(%{data: "[DONE]"}, _model) do
        # Provider should have accumulated usage data
        [ReqLLM.StreamChunk.meta(%{terminal?: true})]
      end

  """
  @callback decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]

  @doc """
  Initialize provider-specific streaming state (optional).

  This callback allows providers to set up stateful transformations for streaming
  responses. The returned state will be threaded through `decode_stream_event/3` calls
  and passed to `flush_stream_state/2` when the stream ends.

  ## Parameters

    * `model` - The `LLMDB.Model` struct

  ## Returns

  Provider-specific state of any type. Commonly a map with transformation state.

  ## Examples

      # Initialize state for <think> tag parsing
      def init_stream_state(_model) do
        %{mode: :text, buffer: ""}
      end

  """
  @callback init_stream_state(LLMDB.Model.t()) :: any()

  @doc """
  Decode streaming event with provider-specific state (optional, alternative to decode_stream_event/2).

  This stateful variant of `decode_stream_event/2` allows providers to maintain state
  across streaming chunks. Use this when your provider needs to accumulate data or
  track parsing state across multiple streaming events.

  If both `decode_stream_event/3` and `decode_stream_event/2` are defined, the 3-arity
  version takes precedence during streaming.

  ## Parameters

    * `event` - Parsed streaming event map (SSE events have `:event`, `:data`, etc.)
    * `model` - The `LLMDB.Model` struct
    * `provider_state` - Current provider state from `init_stream_state/1`

  ## Returns

  `{chunks, new_provider_state}` where:
    * `chunks` - List of StreamChunk structs to emit
    * `new_provider_state` - Updated state for next event

  ## Examples

      def decode_stream_event(event, model, state) do
        chunks = ReqLLM.Provider.Defaults.default_decode_stream_event(event, model)
        
        Enum.reduce(chunks, {[], state}, fn chunk, {acc, st} ->
          case chunk.type do
            :content ->
              {emitted, new_st} = transform_content(st, chunk.text)
              {acc ++ emitted, new_st}
            _ ->
              {acc ++ [chunk], st}
          end
        end)
      end

  """
  @callback decode_stream_event(map(), LLMDB.Model.t(), any()) ::
              {[ReqLLM.StreamChunk.t()], any()}

  @doc """
  Flush buffered provider state when stream ends (optional).

  This callback is invoked when the stream completes, allowing providers to emit
  any buffered content that hasn't been sent yet. This is useful for stateful
  transformations that may hold partial data waiting for completion signals.

  ## Parameters

    * `model` - The `LLMDB.Model` struct
    * `provider_state` - Final provider state from last `decode_stream_event/3`

  ## Returns

  `{chunks, new_provider_state}` where:
    * `chunks` - List of final StreamChunk structs to emit
    * `new_provider_state` - Updated state (often with buffer cleared)

  ## Examples

      def flush_stream_state(_model, %{buffer: ""} = state) do
        {[], state}
      end

      def flush_stream_state(_model, %{mode: :thinking, buffer: text} = state) do
        {[ReqLLM.StreamChunk.thinking(text)], %{state | buffer: ""}}
      end

  """
  @callback flush_stream_state(LLMDB.Model.t(), any()) ::
              {[ReqLLM.StreamChunk.t()], any()}

  @doc """
  Parse raw binary stream protocol data into events.

  This callback allows providers to implement custom streaming protocols (SSE, AWS Event Stream,
  etc.) while maintaining a consistent interface. The default implementation uses SSE parsing.

  ## Parameters

    * `chunk` - Raw binary chunk from the HTTP stream
    * `state` - Opaque parser state from previous incomplete chunks

  ## Returns

    * `{:ok, events, state}` - Successfully parsed events with updated parser state
    * `{:incomplete, state}` - Need more data, return updated parser state
    * `{:error, reason}` - Parse error

  ## Examples

      # Default SSE implementation (provided automatically)
      def parse_stream_protocol(chunk, state) do
        {events, new_state} = ReqLLM.Streaming.SSE.accumulate_and_parse(chunk, state)
        {:ok, events, new_state}
      end

      # Custom binary protocol (e.g., AWS Event Stream)
      def parse_stream_protocol(chunk, state) do
        data = (state || "") <> chunk
        case ReqLLM.AWSEventStream.parse_binary(data) do
          {:ok, events, rest} -> {:ok, events, rest}
          {:incomplete, data} -> {:incomplete, data}
          {:error, reason} -> {:error, reason}
        end
      end

  """
  @callback parse_stream_protocol(binary(), term()) ::
              {:ok, [map()], term()} | {:incomplete, term()} | {:error, term()}

  @doc """
  Picks the stream protocol parser for a request, in the shape of
  `parse_stream_protocol/2`. `nil` falls back to `parse_stream_protocol/2`.
  """
  @callback stream_protocol_parser(LLMDB.Model.t(), keyword()) ::
              (binary(), term() ->
                 {:ok, [map()], term()} | {:incomplete, term()} | {:error, term()})
              | nil

  @doc """
  Selects the provider streaming transport.

  The default transport is `:http`. Providers can return `:websocket` for the
  OpenAI WebSocket path or `:in_process` when they produce canonical
  `ReqLLM.StreamChunk` values without a network request.
  """
  @callback stream_transport(LLMDB.Model.t(), keyword()) ::
              :http | :websocket | :in_process

  @doc """
  Builds a provider-owned stream of canonical chunks.

  This callback is used when `stream_transport/2` returns `:in_process`. The
  returned enumerable must emit `ReqLLM.StreamChunk` structs. It can emit
  `{:error, reason}` to fail the stream.

  Return an enumerable directly when task termination is enough for cleanup.
  Return `ReqLLM.Provider.InProcessStream` when the provider also needs an
  explicit callback for cancellation or timeouts.

  ## Examples

      def stream_transport(_model, _opts), do: :in_process

      def attach_in_process_stream(model, context, opts) do
        {:ok, canonical_chunk_stream(model, context, opts)}
      end

      def attach_in_process_stream(model, context, opts) do
        subscription = subscribe(model, context, opts)

        {:ok,
         ReqLLM.Provider.InProcessStream.new(subscription,
           cancel: fn -> cancel_subscription(subscription) end
         )}
      end

  """
  @callback attach_in_process_stream(
              LLMDB.Model.t(),
              ReqLLM.Context.t(),
              keyword()
            ) ::
              {:ok, Enumerable.t() | ReqLLM.Provider.InProcessStream.t()}
              | {:error, term()}

  @doc """
  Returns thinking/reasoning constraints for models with extended thinking capability.

  Some providers (e.g., AWS Bedrock, Google Vertex AI) have platform-specific requirements
  when extended thinking is enabled:
  - Fixed temperature value (typically 1.0)
  - Minimum max_tokens to accommodate thinking budget

  Returns a map with:
  - `:required_temperature` - Temperature that must be used (float)
  - `:min_max_tokens` - Minimum max_tokens value (integer)

  Returns `:none` if no special constraints apply.

  ## Examples

      # Provider with thinking constraints
      def thinking_constraints do
        %{required_temperature: 1.0, min_max_tokens: 4001}
      end

      # Provider without thinking constraints
      def thinking_constraints, do: :none

  """
  @callback thinking_constraints() ::
              %{required_temperature: float(), min_max_tokens: pos_integer()} | :none

  @doc """
  Checks if an exception indicates missing credentials for this provider.

  This optional callback allows providers to identify credential-related errors
  so the fixture system can fall back to existing fixtures during recording when
  credentials are unavailable.

  ## Parameters

    * `exception` - The exception to check

  ## Returns

    * `true` - Exception indicates missing credentials
    * `false` - Exception is not credential-related

  ## Examples

      # Google provider checking for missing API key
      def credential_missing?(%ReqLLM.Error.Invalid.Parameter{parameter: param}) do
        String.contains?(param, "api_key") and
          String.contains?(param, "GOOGLE_API_KEY")
      end
      def credential_missing?(_), do: false
  """
  @callback credential_missing?(Exception.t()) :: boolean()

  @doc """
  Declares the decision wire protocols implemented by this provider's evaluation
  adapter. Evaluation requires both this declaration and a compatible, explicitly
  supported model execution contract. Registration or `prepare_request/4` alone
  does not enable evaluation. Supported protocols are `typesafe_systemone`,
  `openrouter_decisions`, `openai_decisions`, and `google_decisions`.
  """
  @callback evaluation_protocols() :: [String.t()]

  @doc "Returns the module implementing `ReqLLM.Batch.Adapter` for this provider."
  @callback batch_adapter() :: module()

  @doc """
  Returns whether this provider can embed `ReqLLM.Message.ContentPart` inputs
  (images, audio, video, documents) and inputs made of several parts with
  `model`. `ReqLLM.embed/3` refuses both for providers that don't implement it.
  """
  @callback multimodal_embedding?(LLMDB.Model.t()) :: boolean()

  @doc "Builds a Finch request for an HTTP stream without sending it."
  @callback attach_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
              {:ok, Finch.Request.t()} | {:error, term()}

  @optional_callbacks [
    attach_stream: 4,
    batch_adapter: 0,
    multimodal_embedding?: 1,
    evaluation_protocols: 0,
    normalize_model_id: 1,
    extract_usage: 2,
    default_env_key: 0,
    translate_options: 3,
    tool_call_id_policy: 3,
    build_body: 4,
    decode_stream_event: 2,
    decode_stream_event: 3,
    init_stream_state: 1,
    flush_stream_state: 2,
    parse_stream_protocol: 2,
    stream_protocol_parser: 2,
    stream_transport: 2,
    attach_in_process_stream: 3,
    thinking_constraints: 0,
    credential_missing?: 1,
    normalize_max_tokens_default: 3,
    oauth_provider_id: 0,
    refresh_oauth_credentials: 2
  ]

  defmacro __before_compile__(env) do
    ReqLLM.Provider.Contract.validate_compiled!(env)
    provider_id = Module.get_attribute(env.module, :req_llm_provider_id)
    wire_callback = wire_protocol_callback(env.module)

    quote do
      ReqLLM.Provider.Options.validate_provider_schema_keys!(
        unquote(provider_id),
        @provider_schema
      )

      @compiled_provider_schema NimbleOptions.new!(@provider_schema)
      @compiled_provider_option_keys Keyword.keys(@provider_schema)
      @compiled_extended_generation_schema NimbleOptions.new!(
                                             Keyword.merge(
                                               ReqLLM.Provider.Options.generation_schema().schema,
                                               @provider_schema
                                             )
                                           )

      def provider_schema, do: @compiled_provider_schema

      def supported_provider_options, do: @compiled_provider_option_keys

      def provider_extended_generation_schema, do: @compiled_extended_generation_schema

      unquote(wire_callback)
    end
  end

  defp wire_protocol_callback(module) do
    protocol = Module.get_attribute(module, :req_llm_wire_protocol)

    if is_atom(protocol) and protocol not in [nil, false] and
         not Module.defines?(module, {:resolved_wire_protocol, 3}) do
      quote do
        @doc false
        @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) :: atom()
        def resolved_wire_protocol(_model, operation, _opts)
            when operation in [:chat, :object],
            do: unquote(protocol)

        def resolved_wire_protocol(_model, _operation, _opts), do: :provider
      end
    end
  end

  defmacro __using__(opts) do
    provider_id = Keyword.fetch!(opts, :id)
    default_base_url = Keyword.fetch!(opts, :default_base_url)
    default_env_key = Keyword.get(opts, :default_env_key)
    supported_operations = Keyword.get(opts, :supported_operations)
    auth = Keyword.get(opts, :auth)

    first_party? = match?(["ReqLLM", "Providers" | _], Module.split(__CALLER__.module))

    wire_protocol =
      Keyword.get(opts, :wire_protocol, if(first_party?, do: :openai_chat, else: nil))

    validate_identity!(provider_id, default_base_url, default_env_key)
    validate_capabilities!(supported_operations, wire_protocol, auth)

    env_key =
      if default_env_key == :llmdb do
        quote do: ReqLLM.Keys.catalog_env_key(unquote(provider_id))
      else
        default_env_key
      end

    quote do
      @behaviour ReqLLM.Provider

      use ReqLLM.Provider.Defaults

      Module.register_attribute(__MODULE__, :provider_schema, accumulate: false)
      @provider_schema []
      @req_llm_provider_id unquote(provider_id)
      @req_llm_wire_protocol unquote(wire_protocol)

      def provider_id, do: unquote(provider_id)
      def default_base_url, do: unquote(default_base_url)
      def base_url, do: default_base_url()

      unquote(
        if default_env_key do
          quote do
            @doc "Returns the environment variable name for this provider’s default API key."
            @impl ReqLLM.Provider
            def default_env_key, do: unquote(env_key)
          end
        end
      )

      unquote(
        if auth do
          quote do
            @doc false
            def default_auth, do: unquote(auth)
          end
        end
      )

      unquote(request_callbacks(supported_operations))

      defoverridable default_base_url: 0

      @before_compile ReqLLM.Provider
    end
  end

  defp request_callbacks(operations) when operations in [nil, false], do: nil

  defp request_callbacks(operations) do
    quote do
      @impl ReqLLM.Provider
      def prepare_request(operation, model_spec, input, opts)
          when operation in unquote(operations) do
        ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
      end

      def prepare_request(operation, _model_spec, _input, _opts) do
        ReqLLM.Provider.Defaults.RequestPreparation.unsupported_operation(
          __MODULE__,
          operation,
          unquote(operations)
        )
      end

      defoverridable prepare_request: 4
    end
  end

  defp validate_identity!(provider_id, default_base_url, default_env_key) do
    if !is_atom(provider_id) do
      raise ArgumentError, "Provider :id must be an atom, got: #{inspect(provider_id)}"
    end

    if !is_binary(default_base_url) do
      raise ArgumentError,
            "Provider :default_base_url must be a string, got: #{inspect(default_base_url)}"
    end

    if default_env_key not in [nil, false, :llmdb] and not is_binary(default_env_key) do
      raise ArgumentError,
            "Provider :default_env_key must be a string or :llmdb, got: #{inspect(default_env_key)}"
    end
  end

  defp validate_capabilities!(supported_operations, wire_protocol, auth) do
    if supported_operations &&
         !(is_list(supported_operations) and Enum.all?(supported_operations, &is_atom/1)) do
      raise ArgumentError,
            "Provider :supported_operations must be a list of atoms, got: " <>
              inspect(supported_operations)
    end

    if wire_protocol && (not is_atom(wire_protocol) or wire_protocol == true) do
      raise ArgumentError,
            "Provider :wire_protocol must be an atom or false/nil, got: " <>
              inspect(wire_protocol)
    end

    if auth && auth not in [:bearer, :optional_bearer, :none] do
      raise ArgumentError,
            "Provider :auth must be one of :bearer, :optional_bearer, or :none, got: " <>
              inspect(auth)
    end
  end

  @doc """
  Default implementation of parse_stream_protocol using SSE parsing.

  Providers can override this to implement custom streaming protocols.
  """
  def parse_stream_protocol(chunk, state) do
    {events, new_state} = ReqLLM.Streaming.SSE.accumulate_and_parse(chunk, state)
    {:ok, events, new_state}
  end

  @doc """
  Registry function with bang syntax (raises on error).
  """
  @spec get!(atom()) :: module()
  def get!(provider_id) do
    case ReqLLM.provider(provider_id) do
      {:ok, module} ->
        module

      {:error, error} ->
        raise error
    end
  end
end

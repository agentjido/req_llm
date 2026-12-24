defmodule Plumbline.Api.ProviderTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Provider do
    @callback attach(Req.Request.t(), LLMDB.Model.t(), keyword()) :: Req.Request.t()
    @callback attach_in_process_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
                {:error, term()} | {:ok, Enumerable.t() | ReqLLM.Provider.InProcessStream.t()}
    @callback attach_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
                {:error, Exception.t()} | {:ok, Finch.Request.t()}
    @callback batch_adapter() :: module()
    @callback build_body(Req.Request.t()) :: map()
    @callback credential_missing?(Exception.t()) :: boolean()
    @callback decode_response({Req.Request.t(), Req.Response.t()}) ::
                {Req.Request.t(), Exception.t() | Req.Response.t()}
    @callback decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @callback decode_stream_event(map(), LLMDB.Model.t(), any()) ::
                {[ReqLLM.StreamChunk.t()], any()}
    @callback default_env_key() :: String.t()
    @callback encode_body(Req.Request.t()) :: Req.Request.t()
    @callback evaluation_protocols() :: [String.t()]
    @callback extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, term()} | {:ok, map()}
    @callback flush_stream_state(LLMDB.Model.t(), any()) :: {[ReqLLM.StreamChunk.t()], any()}
    @callback init_stream_state(LLMDB.Model.t()) :: any()
    @callback multimodal_embedding?(LLMDB.Model.t()) :: boolean()
    @callback normalize_max_tokens_default(operation(), LLMDB.Model.t(), pos_integer()) ::
                pos_integer()
    @callback normalize_model_id(String.t()) :: String.t()
    @callback oauth_provider_id() :: String.t()
    @callback parse_stream_protocol(binary(), term()) ::
                {:error, term()} | {:incomplete, term()} | {:ok, [map()], term()}
    @callback prepare_request(operation(), LLMDB.Model.t() | term(), term(), keyword()) ::
                {:error, Exception.t()} | {:ok, Req.Request.t()}
    @callback refresh_oauth_credentials(map(), keyword()) :: {:error, String.t()} | {:ok, map()}
    @callback stream_protocol_parser(LLMDB.Model.t(), keyword()) ::
                (binary(), term() ->
                   {:error, term()} | {:incomplete, term()} | {:ok, [map()], term()})
                | nil
    @callback stream_transport(LLMDB.Model.t(), keyword()) :: :http | :in_process | :websocket
    @callback thinking_constraints() ::
                %{required_temperature: float(), min_max_tokens: pos_integer()} | :none
    @callback tool_call_id_policy(operation(), LLMDB.Model.t() | map(), keyword() | map()) ::
                keyword() | map()
    @callback translate_options(operation(), LLMDB.Model.t(), keyword()) ::
                {keyword(), [String.t()]}
    @optional_callbacks attach_in_process_stream: 3
    @optional_callbacks attach_stream: 4
    @optional_callbacks batch_adapter: 0
    @optional_callbacks build_body: 1
    @optional_callbacks credential_missing?: 1
    @optional_callbacks decode_stream_event: 2
    @optional_callbacks decode_stream_event: 3
    @optional_callbacks default_env_key: 0
    @optional_callbacks evaluation_protocols: 0
    @optional_callbacks extract_usage: 2
    @optional_callbacks flush_stream_state: 2
    @optional_callbacks init_stream_state: 1
    @optional_callbacks multimodal_embedding?: 1
    @optional_callbacks normalize_max_tokens_default: 3
    @optional_callbacks normalize_model_id: 1
    @optional_callbacks oauth_provider_id: 0
    @optional_callbacks parse_stream_protocol: 2
    @optional_callbacks refresh_oauth_credentials: 2
    @optional_callbacks stream_protocol_parser: 2
    @optional_callbacks stream_transport: 2
    @optional_callbacks thinking_constraints: 0
    @optional_callbacks tool_call_id_policy: 3
    @optional_callbacks translate_options: 3
    @spec get!(atom()) :: module()
    @spec parse_stream_protocol(binary(), ReqLLM.Streaming.SSE.parser_state() | binary()) ::
            {:ok, [map()], ReqLLM.Streaming.SSE.parser_state()}
    @type operation() :: :chat | :embed | :moderate | atom()
  end

  public_api ReqLLM.Provider.ChunkAccumulator do
    @function finalize_ordered_content: 1
    @spec finalize_annotations(t()) :: [term()]
    @spec finalize_content_parts(t()) :: [ReqLLM.Message.ContentPart.t()]
    @spec finalize_finish_reason(t()) :: String.t() | atom() | nil
    @spec finalize_logprobs(t()) :: [term()]
    @spec finalize_message(t()) :: ReqLLM.Message.t() | nil
    @spec finalize_ordered_content(t(), keyword()) :: [ReqLLM.Message.ContentPart.t()]
    @spec finalize_reasoning_details(t()) :: [term()]
    @spec finalize_text(t()) :: String.t()
    @spec finalize_thinking(t()) :: String.t()
    @spec finalize_tool_calls_for_response(t()) :: [map()]
    @spec finalize_usage(t()) :: map() | nil
    @spec new() :: t()
    @spec ordered_content?(t()) :: boolean()
    @spec push(t(), ReqLLM.StreamChunk.t()) :: t()
    @spec reduce(t(), [ReqLLM.StreamChunk.t()]) :: t()
    @struct annotations: :optional,
            arg_fragments: :optional,
            content_events: :optional,
            content_parts: :optional,
            finish_reason: :optional,
            logprobs: :optional,
            reasoning_details: :optional,
            segmented_text?: :optional,
            text_content: :optional,
            thinking_content: :optional,
            tool_call_metadata: :optional,
            tool_calls: :optional,
            usage: :optional
    @type content_event() ::
            {:content_part, ReqLLM.Message.ContentPart.t()}
            | {:text, iodata(), text_boundary()}
            | {:thinking, iodata()}
    @type t() :: %ReqLLM.Provider.ChunkAccumulator{
            annotations: [term()],
            arg_fragments: %{optional(non_neg_integer()) => iodata()},
            content_events: [content_event()],
            content_parts: [ReqLLM.Message.ContentPart.t()],
            finish_reason: String.t() | atom() | nil,
            logprobs: [term()],
            reasoning_details: [term()],
            segmented_text?: boolean(),
            text_content: iodata(),
            thinking_content: iodata(),
            tool_call_metadata: %{optional(non_neg_integer()) => map()},
            tool_calls: [tool_call_record()],
            usage: map() | nil
          }
    @type text_boundary() :: nil | {String.t(), non_neg_integer()}
    @type tool_call_record() :: %{
            :id => String.t(),
            :name => String.t(),
            :arguments => term(),
            :index => non_neg_integer(),
            optional(:builtin?) => true,
            optional(:expects_arg_fragments) => true,
            optional(:metadata) => map()
          }
  end

  public_api ReqLLM.Provider.Defaults do
    @function finch_option: 1
    @function merge_finch_options: 1
    @function prepare_json_schema_object_request: 4
    @macro __using__: 1
    @spec build_openai_chat_body(Req.Request.t()) :: map()
    @spec decode_response_body_openai_format(map(), LLMDB.Model.t()) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec default_attach(module(), Req.Request.t(), term(), keyword()) :: Req.Request.t()
    @spec default_attach_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
            {:error, Exception.t()} | {:ok, Finch.Request.t()}
    @spec default_build_body(Req.Request.t()) :: map()
    @spec default_decode_response({Req.Request.t(), Req.Response.t()}) ::
            {Req.Request.t(), Exception.t() | Req.Response.t()}
    @spec default_decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec default_display_name(module()) :: String.t()
    @spec default_encode_body(Req.Request.t()) :: Req.Request.t()
    @spec default_extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, term()} | {:ok, map()}
    @spec default_translate_options(atom(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
    @spec encode_body_from_map(Req.Request.t(), map()) :: Req.Request.t()
    @spec encode_context_to_openai_format(ReqLLM.Context.t(), String.t()) :: map()
    @spec encode_context_to_openai_format(ReqLLM.Context.t(), String.t(), keyword()) :: map()
    @spec extra_option_keys(module()) :: [atom()]
    @spec fetch_api_key_and_extra_options(module(), LLMDB.Model.t(), keyword()) ::
            {binary(), [atom()]}
    @spec filter_req_opts(keyword()) :: keyword()
    @spec finch_option(Req.Request.t(), keyword()) :: keyword()
    @spec media_type_to_extension(String.t()) :: String.t()
    @spec merge_finch_options(keyword(), keyword()) :: keyword()
    @spec normalize_openai_annotations(term()) :: [map()]
    @spec prepare_chat_request(module(), term(), term(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec prepare_embedding_request(module(), term(), term(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec prepare_json_schema_object_request(module(), term(), term(), keyword(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec prepare_object_request(module(), term(), term(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec prepare_speech_request(module(), term(), String.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec prepare_transcription_request(module(), term(), binary(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec validate_image_only_attachments(ReqLLM.Context.t()) :: :ok | {:error, String.t()}
  end

  public_api ReqLLM.Provider.Defaults.ResponseBuilder do
    @spec build_content_parts(String.t(), String.t(), [ReqLLM.ToolCall.t()]) :: [
            ReqLLM.Message.ContentPart.t()
          ]
    @spec normalize_tool_calls([ReqLLM.ToolCall.t() | map()]) :: [ReqLLM.ToolCall.t()]
  end

  public_api ReqLLM.Provider.InProcessStream do
    @function new: 1
    @spec new(Enumerable.t(), keyword()) :: t()
    @struct cancel: :optional, stream: :required
    @type t() :: %ReqLLM.Provider.InProcessStream{
            cancel: (-> any()) | nil,
            stream: Enumerable.t()
          }
  end

  public_api ReqLLM.Provider.Options do
    @function put_model_max_tokens_default: 2
    @spec all_generation_keys() :: [atom()]
    @spec compose_schema(NimbleOptions.t(), module()) :: NimbleOptions.t()
    @spec effective_base_url(module(), LLMDB.Model.t(), keyword()) :: String.t()
    @spec extract_generation_opts(keyword()) :: keyword()
    @spec extract_provider_options(keyword()) :: {keyword(), keyword()}
    @spec filter_generation_options(keyword(), [atom()]) :: keyword()
    @spec generation_schema() :: NimbleOptions.t()
    @spec generation_subset_schema([atom()]) :: NimbleOptions.t()
    @spec merge_with_defaults(keyword(), keyword()) :: keyword()
    @spec process!(module(), atom(), LLMDB.Model.t(), keyword()) :: keyword()
    @spec process(module(), atom(), LLMDB.Model.t(), keyword()) ::
            {:error, term()} | {:ok, keyword()}
    @spec process_stream!(module(), atom(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
            keyword()
    @spec put_model_max_tokens_default(
            keyword(),
            LLMDB.Model.t() | ReqLLM.model_input(),
            keyword()
          ) ::
            keyword()
    @spec validate_generation_options(keyword(), only: [atom()]) ::
            {:error, NimbleOptions.ValidationError.t()} | {:ok, keyword()}
  end

  public_api ReqLLM.Provider.ResponseBuilder do
    @callback build_response(chunks(), metadata(), opts()) ::
                {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec for_model(LLMDB.Model.t()) :: module()
    @type chunks() :: [ReqLLM.StreamChunk.t()]
    @type metadata() :: %{
            optional(:usage) => map(),
            optional(:finish_reason) => atom(),
            optional(:response_id) => String.t(),
            optional(:provider_meta) => map()
          }
    @type opts() :: [context: ReqLLM.Context.t(), model: LLMDB.Model.t()]
  end

  public_api ReqLLM.Provider.Utils do
    @spec ensure_parsed_body(term()) :: term()
    @spec extract_custom_headers(keyword() | map() | nil) :: [{binary(), binary()}]
    @spec maybe_put(keyword(), atom(), term()) :: keyword()
    @spec maybe_put(map(), term(), term()) :: map()
    @spec maybe_put_json_content_type(Req.Request.t()) :: Req.Request.t()
    @spec maybe_put_skip(keyword() | map(), atom(), term(), list()) :: keyword() | map()
    @spec presence(term()) :: binary() | nil
    @spec present_env(String.t()) :: String.t() | nil
    @spec sanitize_url(binary()) :: binary()
    @spec stringify_keys(map()) :: map()
    @spec stringify_keys_deep(term()) :: term()
  end
end

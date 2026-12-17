if Version.match?(System.version(), "~> 1.20") do
  defmodule Plumbline.Api.ReqLLM.ProviderTest do
    use Plumbline.APICase, async: true

    public_api ReqLLM.Provider do
      @type operation() :: :chat | :embed | :moderate | atom()
      @spec get!(atom()) :: module()
      @function parse_stream_protocol: 2
      @callback attach(Req.Request.t(), LLMDB.Model.t(), keyword()) :: Req.Request.t()
      @callback attach_in_process_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
                  {:ok, Enumerable.t() | ReqLLM.Provider.InProcessStream.t()} | {:error, term()}
      @optional_callbacks attach_in_process_stream: 3
      @callback attach_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
                  {:ok, Finch.Request.t()} | {:error, Exception.t()}
      @optional_callbacks attach_stream: 4
      @callback batch_adapter() :: module()
      @optional_callbacks batch_adapter: 0
      @callback build_body(Req.Request.t()) :: map()
      @optional_callbacks build_body: 1
      @callback credential_missing?(Exception.t()) :: boolean()
      @optional_callbacks credential_missing?: 1
      @callback decode_response({Req.Request.t(), Req.Response.t()}) ::
                  {Req.Request.t(), Req.Response.t() | Exception.t()}
      @callback decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
      @optional_callbacks decode_stream_event: 2
      @callback decode_stream_event(map(), LLMDB.Model.t(), any()) ::
                  {[ReqLLM.StreamChunk.t()], any()}
      @optional_callbacks decode_stream_event: 3
      @callback default_env_key() :: String.t()
      @optional_callbacks default_env_key: 0
      @callback encode_body(Req.Request.t()) :: Req.Request.t()
      @callback evaluation_protocols() :: [String.t()]
      @optional_callbacks evaluation_protocols: 0
      @callback extract_usage(term(), LLMDB.Model.t() | nil) :: {:ok, map()} | {:error, term()}
      @optional_callbacks extract_usage: 2
      @callback flush_stream_state(LLMDB.Model.t(), any()) :: {[ReqLLM.StreamChunk.t()], any()}
      @optional_callbacks flush_stream_state: 2
      @callback init_stream_state(LLMDB.Model.t()) :: any()
      @optional_callbacks init_stream_state: 1
      @callback multimodal_embedding?(LLMDB.Model.t()) :: boolean()
      @optional_callbacks multimodal_embedding?: 1
      @callback normalize_max_tokens_default(operation(), LLMDB.Model.t(), pos_integer()) ::
                  pos_integer()
      @optional_callbacks normalize_max_tokens_default: 3
      @callback normalize_model_id(String.t()) :: String.t()
      @optional_callbacks normalize_model_id: 1
      @callback oauth_provider_id() :: String.t()
      @optional_callbacks oauth_provider_id: 0
      @callback parse_stream_protocol(binary(), term()) ::
                  {:ok, [map()], term()} | {:incomplete, term()} | {:error, term()}
      @optional_callbacks parse_stream_protocol: 2
      @callback prepare_request(operation(), LLMDB.Model.t() | term(), term(), keyword()) ::
                  {:ok, Req.Request.t()} | {:error, Exception.t()}
      @callback refresh_oauth_credentials(map(), keyword()) :: {:ok, map()} | {:error, String.t()}
      @optional_callbacks refresh_oauth_credentials: 2
      @callback stream_protocol_parser(LLMDB.Model.t(), keyword()) ::
                  (binary(), term() ->
                     {:ok, [map()], term()} | {:incomplete, term()} | {:error, term()})
                  | nil
      @optional_callbacks stream_protocol_parser: 2
      @callback stream_transport(LLMDB.Model.t(), keyword()) :: :http | :websocket | :in_process
      @optional_callbacks stream_transport: 2
      @callback thinking_constraints() ::
                  %{required_temperature: float(), min_max_tokens: pos_integer()} | :none
      @optional_callbacks thinking_constraints: 0
      @callback tool_call_id_policy(operation(), LLMDB.Model.t() | map(), keyword() | map()) ::
                  map() | keyword()
      @optional_callbacks tool_call_id_policy: 3
      @callback translate_options(operation(), LLMDB.Model.t(), keyword()) ::
                  {keyword(), [String.t()]}
      @optional_callbacks translate_options: 3
    end
  end
end

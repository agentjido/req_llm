defmodule Plumbline.Api.Providers.AmazonBedrockTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.AmazonBedrock do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function decode_response: 1
    @function decode_stream_event: 2
    @function default_env_key: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec attach_embedding(Req.Request.t(), ReqLLM.model_input(), keyword()) :: Req.Request.t()
    @spec default_base_url() :: String.t()
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
    @spec wrap_response(term()) :: ReqLLM.Providers.AmazonBedrock.Response.t() | term()
  end

  public_api ReqLLM.Providers.AmazonBedrock.AWSEventStream do
    @function create_stream: 0
    @spec create_stream(keyword()) :: Enumerable.t()
    @spec parse_binary(binary()) ::
            {:error, atom()} | {:incomplete, binary()} | {:ok, [map()], binary()}
  end

  public_api ReqLLM.Providers.AmazonBedrock.Anthropic do
    @spec extract_usage(term(), LLMDB.Model.t()) :: {:error, atom()} | {:ok, map()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec mantle_headers(keyword()) :: [{String.t(), String.t()}]
    @spec parse_response(map(), keyword() | map()) :: {:ok, ReqLLM.Response.t()}
    @spec parse_stream_chunk(map(), keyword() | map()) ::
            {:error, term()} | {:ok, ReqLLM.StreamChunk.t() | nil}
    @spec preserve_inference_profile?(String.t()) :: true
    @spec supports_converse_tool_choice?() :: true
  end

  public_api ReqLLM.Providers.AmazonBedrock.Batch do
    @function cancel: 2
    @function status: 2
    @function submit: 3
  end

  public_api ReqLLM.Providers.AmazonBedrock.Cohere do
    @spec embedding_request_schema() :: Zoi.schema()
    @spec embedding_response_schema() :: Zoi.schema()
    @spec format_embedding_request(String.t(), String.t() | [String.t()] | nil, keyword()) ::
            {:error, Exception.t()} | {:ok, map()}
    @spec parse_embedding_response(term()) :: {:error, Exception.t()} | {:ok, map()}
  end

  public_api ReqLLM.Providers.AmazonBedrock.Converse do
    @spec decode_stream_event(map(), nil | stream_state()) ::
            {[ReqLLM.StreamChunk.t()], stream_state()}
    @spec flush_stream_state(nil | stream_state()) :: {[ReqLLM.StreamChunk.t()], stream_state()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec init_stream_state() :: stream_state()
    @spec parse_response(map(), keyword() | map()) :: {:ok, ReqLLM.Response.t()}
    @spec parse_stream_chunk(map(), term()) ::
            {:error, :unknown_chunk_type} | {:ok, ReqLLM.StreamChunk.t() | nil}
    @type stream_state() :: %{
            reasoning_blocks: map(),
            next_reasoning_index: non_neg_integer(),
            citation_blocks: map(),
            text_offset: non_neg_integer()
          }
  end

  public_api ReqLLM.Providers.AmazonBedrock.Meta do
    @spec extract_usage(map(), LLMDB.Model.t()) :: {:error, :no_usage} | {:ok, map()}
    @spec format_llama_prompt([ReqLLM.Message.t()]) :: String.t()
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec normalize_tool_schema(map()) :: map()
    @spec parse_response(map(), keyword() | map()) ::
            {:error, String.t()} | {:ok, ReqLLM.Response.t()}
    @spec parse_stream_chunk(map(), keyword() | map()) ::
            {:error, term()} | {:ok, ReqLLM.StreamChunk.t() | nil}
    @spec supports_converse_tool_choice?() :: false
  end

  public_api ReqLLM.Providers.AmazonBedrock.OpenAI do
    @spec extract_usage(term(), LLMDB.Model.t()) :: {:error, :no_usage} | {:ok, map()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(map(), keyword() | map()) ::
            {:error, String.t()} | {:ok, ReqLLM.Response.t()}
    @spec parse_stream_chunk(map(), keyword() | map()) ::
            {:error, term()} | {:ok, ReqLLM.StreamChunk.t() | [ReqLLM.StreamChunk.t()] | nil}
    @spec supports_converse_tool_choice?() :: false
  end

  public_api ReqLLM.Providers.AmazonBedrock.PromptCache do
    @spec apply_converse(map(), config(), String.t() | nil) :: map()
    @spec checkpoint(String.t() | nil) :: map()
    @spec checkpoint?(any()) :: boolean()
    @spec explicit_checkpoint(any()) :: map() | nil
    @spec resolve(keyword()) :: config()
    @spec to_anthropic_opts(keyword()) :: keyword()
    @type config() :: %{
            enabled: boolean(),
            ttl: String.t() | nil,
            message_offset: integer() | nil
          }
  end

  public_api ReqLLM.Providers.AmazonBedrock.Response do
    @spec unwrap_stream_chunk(map()) :: {:error, term()} | {:ok, map()}
    @struct payload: :optional
    @type t() :: %ReqLLM.Providers.AmazonBedrock.Response{payload: term()}
  end

  public_api ReqLLM.Providers.AmazonBedrock.Responses do
    @spec decode_stream_event(map(), LLMDB.Model.t(), map() | nil) ::
            {[ReqLLM.StreamChunk.t()], map()}
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, :no_usage_found} | {:ok, map()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(term(), keyword() | map()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t() | map()}
  end

  public_api ReqLLM.Providers.AmazonBedrock.STS do
    @spec assume_role(keyword()) :: {:error, term()} | {:ok, credentials()}
    @spec parse_credentials(binary()) ::
            {:error, {:parse_error, String.t()} | {:xml_parse_error, Exception.t()}}
            | {:ok, credentials()}
    @type credentials() :: %{
            access_key_id: String.t(),
            secret_access_key: String.t(),
            session_token: String.t(),
            expiration: DateTime.t() | nil
          }
  end
end

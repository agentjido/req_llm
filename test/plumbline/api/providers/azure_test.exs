defmodule Plumbline.Api.Providers.AzureTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.Azure do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function credential_missing?: 1
    @function decode_response: 1
    @function decode_stream_event: 2
    @function default_base_url: 0
    @function default_env_key: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function init_stream_state: 1
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function thinking_constraints: 0
    @function translate_options: 3
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.Azure.Anthropic do
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec decode_stream_event(map(), LLMDB.Model.t(), map() | nil) ::
            {[ReqLLM.StreamChunk.t()], map()}
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, atom()} | {:ok, map()}
    @spec flush_stream_state(map() | nil) :: {[ReqLLM.StreamChunk.t()], map()}
    @spec format_embedding_request(String.t(), term(), keyword()) :: {:error, Exception.t()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec init_stream_state() :: map()
    @spec maybe_clean_thinking_after_translation(keyword(), ReqLLM.Provider.operation()) ::
            keyword()
    @spec parse_response(map(), LLMDB.Model.t(), keyword()) :: {:ok, ReqLLM.Response.t()}
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.Azure.OpenAI do
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, :no_usage} | {:ok, map()}
    @spec format_embedding_request(String.t(), String.t() | [String.t()], keyword()) :: map()
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(map(), LLMDB.Model.t(), keyword()) :: {:ok, ReqLLM.Response.t()}
    @spec pre_validate_options(
            ReqLLM.Provider.operation(),
            LLMDB.Model.t() | String.t(),
            keyword()
          ) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.Azure.ResponsesAPI do
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec decode_stream_event(map(), LLMDB.Model.t(), map() | nil) ::
            {[ReqLLM.StreamChunk.t()], map()}
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, :no_usage_found} | {:ok, map()}
    @spec format_compact_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec format_embedding_request(String.t(), term(), keyword()) :: {:error, Exception.t()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(map(), LLMDB.Model.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t() | map()}
  end
end

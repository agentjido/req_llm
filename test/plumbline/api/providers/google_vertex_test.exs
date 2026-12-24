defmodule Plumbline.Api.Providers.GoogleVertexTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.GoogleVertex do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function decode_stream_event: 2
    @function default_base_url: 0
    @function default_env_key: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function multimodal_embedding?: 1
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec decode_response({Req.Request.t(), Req.Response.t()}) ::
            {Req.Request.t(), Exception.t() | Req.Response.t()}
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.GoogleVertex.Anthropic do
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec decode_stream_event(map(), LLMDB.Model.t(), map() | nil) ::
            {[ReqLLM.StreamChunk.t()], map()}
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, term()} | {:ok, map()}
    @spec flush_stream_state(LLMDB.Model.t(), map() | nil) :: {[ReqLLM.StreamChunk.t()], map()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec init_stream_state() :: map()
    @spec maybe_clean_thinking_after_translation(keyword(), ReqLLM.Provider.operation()) ::
            keyword()
    @spec parse_response(map(), LLMDB.Model.t(), keyword()) :: {:ok, ReqLLM.Response.t()}
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.GoogleVertex.Auth do
    @function fetch_access_token: 1
    @spec fetch_access_token(credential_source(), keyword()) ::
            {:error, term()} | {:ok, %{token: String.t(), expires_at: integer()}}
    @spec get_access_token(credential_source()) :: {:error, term()} | {:ok, String.t()}
    @type credential_source() ::
            :adc
            | :metadata
            | String.t()
            | map()
            | {:refresh_token, map()}
            | {:service_account, String.t() | map()}
            | {:workload_identity, map()}
  end

  public_api ReqLLM.Providers.GoogleVertex.Gemini do
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, term()} | {:ok, map()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(term(), LLMDB.Model.t(), keyword()) :: {:error, term()} | {:ok, term()}
  end

  public_api ReqLLM.Providers.GoogleVertex.OpenAICompat do
    @spec decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
    @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:error, term()} | {:ok, map()}
    @spec format_request(String.t(), ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response([map()] | map(), LLMDB.Model.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t()}
  end

  public_api ReqLLM.Providers.GoogleVertex.TokenCache do
    @function child_spec: 1
    @spec clear_all() :: :ok
    @spec get_or_refresh(
            source :: :adc | String.t() | map() | {:service_account, String.t() | map()},
            opts :: keyword()
          ) :: {:error, term()} | {:ok, access_token :: String.t()}
    @spec get_or_refresh(
            source :: :adc | String.t() | map() | {:service_account, String.t() | map()}
          ) ::
            {:error, term()} | {:ok, access_token :: String.t()}
    @spec invalidate(cache_key :: term()) :: :ok
    @spec start_link(term()) :: GenServer.on_start()
  end
end

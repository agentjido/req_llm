defmodule Plumbline.Api.Providers.GoogleTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.Google do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function decode_response: 1
    @function decode_stream_event: 2
    @function default_base_url: 0
    @function default_env_key: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end

  public_api ReqLLM.Providers.Google.CachedContent do
    @spec create(keyword()) :: {:error, term()} | {:ok, map()}
    @spec delete(keyword()) :: :ok | {:error, term()}
    @spec get(keyword()) :: {:error, term()} | {:ok, map()}
    @spec list(keyword()) :: {:error, term()} | {:ok, term()}
    @spec update(keyword()) :: {:error, term()} | {:ok, map()}
  end

  public_api ReqLLM.Providers.Google.DecisionsAPI do
  end

  public_api ReqLLM.Providers.Google.InteractionsAPI do
    @function cancel: 1
    @function delete: 1
    @function get: 1
    @function stream: 1
    @function wait: 1
    @spec cancel(ReqLLM.Response.t() | String.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t()}
    @spec delete(ReqLLM.Response.t() | String.t(), keyword()) :: :ok | {:error, Exception.t()}
    @spec get(ReqLLM.Response.t() | String.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t()}
    @spec stream(ReqLLM.Response.t() | String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.StreamResponse.t()}
    @spec wait(ReqLLM.Response.t() | String.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t()}
  end

  public_api ReqLLM.Providers.Google.ResponseBuilder do
  end
end

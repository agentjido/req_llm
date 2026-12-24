defmodule Plumbline.Api.Providers.AlibabaTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.Alibaba do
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
    @function translate_options: 3
    @spec supported_provider_options() :: [atom()]
  end

  public_api ReqLLM.Providers.Alibaba.Shared do
    @spec attach_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
            {:error, Exception.t()} | {:ok, Finch.Request.t()}
    @spec build_body(Req.Request.t()) :: map()
    @spec dashscope_keys() :: [atom()]
    @spec encode_body(Req.Request.t()) :: Req.Request.t()
    @spec prepare_request(module(), ReqLLM.Provider.operation(), term(), term(), keyword()) ::
            {:error, Exception.t()} | {:ok, Req.Request.t()}
    @spec provider_schema() :: keyword()
    @spec supported_provider_options() :: [atom()]
    @spec translate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            {keyword(), [String.t()]}
  end
end

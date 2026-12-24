defmodule Plumbline.Api.Providers.MetaTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.Meta do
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
    @function format_request: 1
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec extract_usage(term()) :: {:error, :no_usage} | {:ok, map()}
    @spec format_llama_prompt([ReqLLM.Message.t()]) :: String.t()
    @spec format_request(ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(map(), keyword()) :: {:error, String.t()} | {:ok, ReqLLM.Response.t()}
    @spec parse_stop_reason(term()) :: :length | :stop
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            keyword()
  end

  public_api ReqLLM.Providers.Meta.Llama do
    @function format_request: 1
    @spec extract_usage(term()) :: {:error, :no_usage} | {:ok, map()}
    @spec format_llama_prompt([ReqLLM.Message.t()]) :: String.t()
    @spec format_request(ReqLLM.Context.t(), keyword()) :: map()
    @spec parse_response(map(), keyword()) :: {:error, String.t()} | {:ok, ReqLLM.Response.t()}
    @spec parse_stop_reason(term()) :: :length | :stop
  end
end

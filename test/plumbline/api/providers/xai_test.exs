defmodule Plumbline.Api.Providers.XaiTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.XAI do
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
    @spec determine_output_mode(LLMDB.Model.t(), keyword()) :: :json_schema | :tool_strict
    @spec pre_validate_options(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
            keyword()
    @spec supports_native_structured_outputs?(LLMDB.Model.t() | binary()) :: boolean()
    @spec supports_strict_tools?(LLMDB.Model.t() | binary()) :: boolean()
  end

  public_api ReqLLM.Providers.XAI.ImagesAPI do
  end
end

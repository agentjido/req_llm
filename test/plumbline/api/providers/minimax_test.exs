defmodule Plumbline.Api.Providers.MinimaxTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.Minimax do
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
            keyword()
    @spec video_api_mod(LLMDB.Model.t()) :: module()
  end

  public_api ReqLLM.Providers.Minimax.ImagesAPI do
  end

  public_api ReqLLM.Providers.Minimax.ResponseBuilder do
  end

  public_api ReqLLM.Providers.Minimax.VideoAPI do
    @spec base_url() :: String.t()
    @spec query_path(String.t()) :: String.t()
  end

  public_api ReqLLM.Providers.Minimax.VideoAPIV1 do
    @spec base_url() :: String.t()
    @spec query_path(String.t()) :: String.t()
    @spec retrieve_path(String.t()) :: String.t()
    @spec upload_path() :: String.t()
  end
end

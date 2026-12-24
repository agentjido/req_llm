defmodule Plumbline.Api.Providers.CatalogGatewayTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.CatalogGateway do
    @function attach: 3
    @function attach_stream: 4
    @function base_url: 0
    @function build_body: 1
    @function decode_response: 1
    @function decode_stream_event: 2
    @function default_base_url: 0
    @function encode_body: 1
    @function extract_usage: 2
    @function prepare_request: 4
    @function provider_extended_generation_schema: 0
    @function provider_id: 0
    @function provider_schema: 0
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec streaming_http(LLMDB.Model.t(), String.t(), keyword()) :: %{
            path: String.t(),
            headers: [{String.t(), String.t()}]
          }
  end
end

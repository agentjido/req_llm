defmodule Plumbline.Api.Providers.OpenAiCodexTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.OpenAICodex do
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
    @function start_responses_session: 1
    @function supported_provider_options: 0
    @function translate_options: 3
    @spec account_id_from_token(String.t() | nil) :: String.t() | nil
    @spec attach_websocket_stream(LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
            {:error, Exception.t()} | {:ok, map()}
    @spec should_retry?(Req.Request.t(), Exception.t() | Req.Response.t()) ::
            false | {:delay, non_neg_integer()}
    @spec start_responses_session(LLMDB.Model.t(), keyword()) :: GenServer.on_start()
  end
end

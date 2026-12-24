defmodule Plumbline.Api.TranscriptionTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Transcription do
    @function transcribe!: 2
    @function transcribe: 2
    @function transcribe_detailed!: 2
    @function transcribe_detailed: 2
    @spec schema() :: NimbleOptions.t()
    @spec transcribe!(
            ReqLLM.model_input(),
            String.t() | {:base64, String.t(), String.t()} | {:binary, binary(), String.t()},
            keyword()
          ) :: ReqLLM.Transcription.Result.t() | no_return()
    @spec transcribe(
            ReqLLM.model_input(),
            String.t() | {:base64, String.t(), String.t()} | {:binary, binary(), String.t()},
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.Transcription.Result.t()}
    @spec transcribe_detailed!(
            ReqLLM.model_input(),
            String.t() | {:base64, String.t(), String.t()} | {:binary, binary(), String.t()},
            keyword()
          ) :: ReqLLM.Transcription.DetailedResult.t() | no_return()
    @spec transcribe_detailed(
            ReqLLM.model_input(),
            String.t() | {:base64, String.t(), String.t()} | {:binary, binary(), String.t()},
            keyword()
          ) :: {:error, term()} | {:ok, ReqLLM.Transcription.DetailedResult.t()}
  end

  public_api ReqLLM.Transcription.DetailedResult do
    @struct call_metadata: :required, result: :required
    @type call_metadata() :: %{
            :model => String.t(),
            :provider => atom(),
            optional(:usage) => map(),
            optional(:request_id) => String.t(),
            optional(:response_id) => String.t(),
            optional(:warnings) => [String.t()],
            optional(:timings) => map(),
            optional(:provider_metadata) => map()
          }
    @type t() :: %ReqLLM.Transcription.DetailedResult{
            call_metadata: call_metadata(),
            result: ReqLLM.Transcription.Result.t()
          }
  end

  public_api ReqLLM.Transcription.Result do
    @struct duration_in_seconds: :optional,
            language: :optional,
            segments: :optional,
            text: :optional
    @type segment() :: %{
            optional(:speaker) => String.t(),
            text: String.t(),
            start_second: float(),
            end_second: float()
          }
    @type t() :: %ReqLLM.Transcription.Result{
            duration_in_seconds: float() | nil,
            language: String.t() | nil,
            segments: [segment()],
            text: String.t()
          }
  end
end

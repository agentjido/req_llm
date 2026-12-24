defmodule Plumbline.Api.SpeechTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Speech do
    @function speak!: 2
    @function speak: 2
    @function speak_detailed!: 2
    @function speak_detailed: 2
    @spec schema() :: NimbleOptions.t()
    @spec speak!(ReqLLM.model_input(), String.t(), keyword()) ::
            ReqLLM.Speech.Result.t() | no_return()
    @spec speak(ReqLLM.model_input(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Speech.Result.t()}
    @spec speak_detailed!(ReqLLM.model_input(), String.t(), keyword()) ::
            ReqLLM.Speech.DetailedResult.t() | no_return()
    @spec speak_detailed(ReqLLM.model_input(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Speech.DetailedResult.t()}
  end

  public_api ReqLLM.Speech.DetailedResult do
    @struct call_metadata: :required, result: :required
    @type call_metadata() :: %{
            :model => String.t(),
            :provider => atom(),
            optional(:status) => non_neg_integer(),
            optional(:usage) => map(),
            optional(:request_id) => String.t(),
            optional(:response_id) => String.t(),
            optional(:warnings) => [String.t()],
            optional(:timings) => map(),
            optional(:provider_metadata) => map()
          }
    @type t() :: %ReqLLM.Speech.DetailedResult{
            call_metadata: call_metadata(),
            result: ReqLLM.Speech.Result.t()
          }
  end

  public_api ReqLLM.Speech.Result do
    @struct audio: :optional,
            duration_in_seconds: :optional,
            format: :optional,
            media_type: :optional
    @type t() :: %ReqLLM.Speech.Result{
            audio: binary(),
            duration_in_seconds: float() | nil,
            format: String.t(),
            media_type: String.t()
          }
  end
end

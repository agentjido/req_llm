defmodule ReqLLM.Providers.StepFunAI do
  @moduledoc """
  StepFun Global provider for chat, speech generation, and transcription.

  Set `STEPFUN_API_KEY` to use this provider. Speech and transcription use
  `ReqLLM.speak/3` and `ReqLLM.transcribe/3`. See the StepFun guide.
  """

  use ReqLLM.Provider,
    id: :stepfun_ai,
    default_base_url: "https://api.stepfun.ai/v1",
    default_env_key: "STEPFUN_API_KEY"

  alias ReqLLM.Providers.StepFun.Shared

  @provider_schema Shared.provider_schema()

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts) do
    Shared.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts) do
    Shared.build_body(operation, model, input, opts)
  end

  @impl ReqLLM.Provider
  def decode_response(request, response) do
    Shared.decode_response(request, response)
  end

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:speech, :transcription]

  @doc false
  @spec resolved_operation_model_ids(:speech | :transcription) :: [String.t()]
  def resolved_operation_model_ids(:speech), do: ~w(stepaudio-3-tts stepaudio-2.5-tts)
  def resolved_operation_model_ids(:transcription), do: ~w(stepaudio-3-asr-max stepaudio-2.5-asr)
end

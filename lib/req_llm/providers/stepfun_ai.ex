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
  def build_body(request), do: Shared.build_body(request)

  @impl ReqLLM.Provider
  def attach_stream(model, context, opts, finch_name) do
    Shared.attach_stream(__MODULE__, model, context, opts, finch_name)
  end

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(_model, operation, _opts) when operation in [:chat, :object],
    do: :openai_chat

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:speech, :transcription]

  @doc false
  @spec resolved_operation_model_ids(:speech | :transcription) :: [String.t()]
  def resolved_operation_model_ids(:speech), do: ~w(stepaudio-3-tts stepaudio-2.5-tts)
  def resolved_operation_model_ids(:transcription), do: ~w(stepaudio-3-asr-max stepaudio-2.5-asr)
end

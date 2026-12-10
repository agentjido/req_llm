defmodule ReqLLM.Providers.AlibabaCN do
  @moduledoc """
  Alibaba Cloud Bailian (DashScope) provider – China/Beijing endpoint.

  OpenAI-compatible Chat Completions API for Qwen family models via DashScope,
  using the mainland China endpoint (`dashscope.aliyuncs.com`).

  This provider shares the same DashScope API key and parameter schema as
  `ReqLLM.Providers.Alibaba` but targets the Beijing region endpoint for
  lower latency within mainland China.

  ## Configuration

      # Add to .env file
      DASHSCOPE_API_KEY=your-api-key

  ## Examples

      # Basic usage
      ReqLLM.generate_text("alibaba_cn:qwen-plus", "Hello!")

      # With search enabled
      ReqLLM.generate_text("alibaba_cn:qwen-plus", "What happened today?",
        provider_options: [enable_search: true]
      )
  """

  use ReqLLM.Provider,
    id: :alibaba_cn,
    default_base_url: "https://dashscope.aliyuncs.com/compatible-mode/v1",
    default_env_key: "DASHSCOPE_API_KEY"

  alias ReqLLM.Providers.Alibaba.Shared

  @provider_schema Shared.provider_schema()

  def supported_provider_options, do: Shared.supported_provider_options()

  @impl ReqLLM.Provider
  defdelegate translate_options(operation, model, opts), to: Shared

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts) do
    Shared.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  @impl ReqLLM.Provider
  defdelegate build_body(request), to: Shared

  @impl ReqLLM.Provider
  defdelegate encode_body(request), to: Shared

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
  @spec resolved_reasoning_contract(LLMDB.Model.t()) :: ReqLLM.Telemetry.reasoning_contract()
  def resolved_reasoning_contract(_model), do: :alibaba_thinking

  @doc false
  @spec resolved_request_reasoning_contract(term(), term()) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def resolved_request_reasoning_contract(_model_family, body),
    do: ReqLLM.Telemetry.Reasoning.body_contract(body, alibaba_reasoning: :alibaba_thinking)
end

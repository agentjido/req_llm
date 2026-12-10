defmodule ReqLLM.Provider.ResolvedExecution do
  @moduledoc false

  @enforce_keys [:host, :provider_module, :wire_protocol, :api_module, :transport]
  defstruct @enforce_keys ++ [response_builder: nil, result_policy: nil]

  @type wire_protocol ::
          :openai_chat
          | :openai_responses
          | :anthropic_messages
          | :provider

  @type t :: %__MODULE__{
          host: atom(),
          provider_module: module(),
          wire_protocol: wire_protocol(),
          api_module: module(),
          transport: ReqLLM.RequestPlan.transport(),
          response_builder: module() | nil,
          result_policy: ReqLLM.RequestPlan.result_policy() | nil
        }
end

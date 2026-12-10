defmodule ReqLLM.Test.CatalogGatewayCatalog do
  @moduledoc false

  alias ReqLLM.Test.CatalogFixture

  def install! do
    model =
      %{
        provider: :llmapi,
        id: "vendor/chat-model",
        catalog_only: false,
        capabilities: %{chat: true, streaming: %{text: true}, tools: %{enabled: true}},
        execution: %{
          text: %{
            supported: true,
            family: "openai_chat_compatible",
            wire_protocol: "openai_chat",
            path: "/chat/completions",
            provider_model_id: "vendor/chat-model"
          }
        },
        pricing: %{
          currency: "USD",
          components: [
            %{id: "token.input", kind: "token", per: 1_000_000, rate: 10.0},
            %{id: "token.output", kind: "token", per: 1_000_000, rate: 20.0}
          ]
        }
      }

    models = [
      model,
      %{model | id: "catalog-only", catalog_only: true},
      %{model | id: "missing-contract", execution: %{}},
      %{model | provider: :vercel},
      %{provider: :openai, id: "registered-model", capabilities: %{chat: true}}
    ]

    CatalogFixture.install!(:req_llm_gateway_fixtures, models)
    %{model: ReqLLM.model!("llmapi:vendor/chat-model"), registry: registry(models)}
  end

  defp registry(models) do
    models
    |> Enum.group_by(& &1.provider)
    |> Map.new(fn {provider, models} ->
      {provider,
       Enum.map(models, fn model ->
         %{"id" => model.id, "capabilities" => model.capabilities, "type" => "text"}
       end)}
    end)
  end
end

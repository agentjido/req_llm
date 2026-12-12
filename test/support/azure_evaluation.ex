defmodule ReqLLM.Test.AzureEvaluation do
  @moduledoc false

  import ExUnit.Assertions, only: [flunk: 1]

  @base_url "https://decision-resource.services.ai.azure.com"
  @questions %{
    urgent: %{type: :boolean, instructions: "Is this urgent?"},
    team: %{
      type: :choice,
      instructions: "Who should handle this?",
      criteria: %{engineering: "Software defects", billing: "Payments"}
    },
    severity: %{
      type: :score,
      instructions: "How severe is the incident?",
      criteria: ["low", "medium", "high"]
    }
  }

  def base_url, do: @base_url
  def questions, do: @questions

  def no_http_options do
    [
      api_key: "test-key",
      base_url: @base_url,
      provider_options: [deployment: "test-deployment"],
      http_options: [adapter: fn _req -> flunk("unexpected HTTP request") end]
    ]
  end
end

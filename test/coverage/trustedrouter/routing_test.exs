defmodule ReqLLM.Coverage.TrustedRouter.RoutingTest do
  use ExUnit.Case, async: false

  @moduletag :coverage
  @moduletag provider: :trustedrouter
  @host "https://api.confidential.trustedrouter.com/v1"
  @model "trustedrouter:trustedrouter/confidential"

  if @model in ReqLLM.Test.ModelMatrix.models_for_provider(:trustedrouter) do
    @tag model: "trustedrouter/confidential"
    test "the confidential gateway selects a route with the required privacy" do
      assert {:ok, response} =
               ReqLLM.generate_text(@model, "Reply with just OK.",
                 base_url: @host,
                 max_tokens: 256,
                 max_retries: 0,
                 provider_options: [provider: %{min_privacy: "confidential"}],
                 fixture: "confidential"
               )

      assert response.finish_reason == :stop
      assert response.provider_meta["trustedrouter"]["routing"]["selected_provider"]
      assert response.usage.provider_cost.cost == response.usage.total_cost
    end
  end
end

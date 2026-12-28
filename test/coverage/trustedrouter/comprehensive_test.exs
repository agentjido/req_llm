defmodule ReqLLM.Coverage.TrustedRouter.ComprehensiveTest do
  # The confidential route needs its own host and privacy requirement.
  use ReqLLM.ProviderTest.Comprehensive,
    provider: :trustedrouter,
    exclude_models: ["trustedrouter:trustedrouter/confidential"]

  @host "https://api.confidential.trustedrouter.com/v1"
  @confidential "trustedrouter:trustedrouter/confidential"

  if @confidential in ReqLLM.Test.ModelMatrix.models_for_provider(:trustedrouter) do
    @tag model: "trustedrouter/confidential", scenario: "basic"
    test "the confidential gateway selects a route with the required privacy" do
      assert {:ok, response} =
               ReqLLM.generate_text(@confidential, "Reply with just OK.",
                 base_url: @host,
                 max_tokens: 256,
                 max_retries: 0,
                 provider_options: [provider: %{min_privacy: "confidential"}],
                 fixture: "basic"
               )

      assert response.finish_reason == :stop
      assert response.provider_meta["trustedrouter"]["routing"]["selected_provider"]
      assert response.usage.provider_cost.cost == response.usage.total_cost
    end
  end

  @deepseek "trustedrouter:deepseek/deepseek-v4-flash"

  if ReqLLM.Test.Fixtures.mode() == :replay and
       @deepseek in ReqLLM.Test.ModelMatrix.models_for_provider(:trustedrouter) do
    @tag :fixture_reuse
    @tag model: "deepseek/deepseek-v4-flash", scenario: "reasoning"
    test "the final SSE usage event preserves reasoning, route and provider cost" do
      params = ReqLLM.Test.Helpers.param_bundles(:trustedrouter)
      prompts = params.reasoning_prompts

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system(prompts.streaming_system),
          ReqLLM.Context.user(prompts.streaming_user)
        ])

      opts =
        Keyword.merge(params.creative,
          temperature: 1.0,
          reasoning_effort: :low,
          max_tokens: ReqLLM.Test.Helpers.token_budget_for(@deepseek),
          fixture: "reasoning_streaming"
        )

      assert {:ok, stream} = ReqLLM.stream_text(@deepseek, context, opts)
      assert {:ok, response} = ReqLLM.StreamResponse.to_response(stream)
      assert response.finish_reason == :stop
      assert byte_size(ReqLLM.Response.thinking(response)) > 0
      assert response.usage.reasoning_tokens == 29
      assert response.usage.total_cost == 14 / 1_000_000
      assert response.provider_meta["trustedrouter"]["routing"]["selected_provider"] == "parasail"
    end
  end
end

defmodule ReqLLM.Coverage.TrustedRouter.ComprehensiveTest do
  use ReqLLM.ProviderTest.Comprehensive, provider: :trustedrouter

  @deepseek "trustedrouter:deepseek/deepseek-v4-flash"

  if @deepseek in ReqLLM.Test.ModelMatrix.models_for_provider(:trustedrouter) do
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

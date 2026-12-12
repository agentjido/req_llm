defmodule ReqLLM.MissingCachePricingTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Test.Billing.UsageFixture
  alias ReqLLM.Usage.Cost

  defp model do
    %LLMDB.Model{
      provider: :openrouter,
      id: "mistralai/mistral-medium-3-5",
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.5},
          %{id: "token.output", kind: "token", per: 1_000_000, rate: 7.5}
        ]
      }
    }
  end

  defp usage do
    %{input_tokens: 3972, cached_tokens: 1792, output_tokens: 2149, total_tokens: 6121}
  end

  test "cached tokens without a rate expose the missing component and omit all costs" do
    assert {:ok, %{pricing: %{status: :unknown, reason: {:missing_component, :cache_read}}}} =
             Cost.breakdown(usage(), model())

    assert {:ok, nil} = ReqLLM.Billing.calculate(usage(), model())

    old_costs = %{
      total_cost: 10.0,
      input_cost: 5.0,
      output_cost: 5.0,
      reasoning_cost: 0.0,
      cost: %{total: 10.0}
    }

    result = Cost.apply(Map.merge(usage(), old_costs), model())
    assert result.pricing == %{status: :unknown, reason: {:missing_component, :cache_read}}
    assert Map.take(result, Map.keys(old_costs)) == %{}
  end

  test "uncached requests and explicit cache pricing still produce costs" do
    uncached = %{input_tokens: 3357, cached_tokens: 0, output_tokens: 887, total_tokens: 4244}
    result = Cost.apply(uncached, model())
    assert result.pricing.status == :priced
    assert_in_delta result.total_cost, 0.011688, 1.0e-10

    model = model()
    cache_rate = %{id: "token.cache_read", kind: "token", per: 1_000_000, rate: 1.5}

    model = %{
      model
      | pricing: %{model.pricing | components: model.pricing.components ++ [cache_rate]}
    }

    result = Cost.apply(usage(), model)
    assert result.pricing.status == :priced
    assert_in_delta result.total_cost, 0.0220755, 1.0e-6
  end

  test "sync and stream responses and telemetry expose the missing cache rate" do
    ReqLLM.Test.TelemetryEvents.attach([[:req_llm, :token_usage]])
    model = model()

    assert {:ok, sync} =
             UsageFixture.buffered(
               model,
               usage(),
               "cache-test",
               "https://openrouter.ai/api/v1/chat/completions"
             )

    expected = %{status: :unknown, reason: {:missing_component, :cache_read}}
    assert sync.body.usage.pricing == expected
    assert sync.private.req_llm.usage.pricing == expected
    refute Map.has_key?(sync.body.usage, :total_cost)

    assert_receive {:telemetry_event, [:req_llm, :token_usage], %{pricing: ^expected},
                    %{mode: :sync}}

    assert {:ok, response} = UsageFixture.streamed(model, usage())
    assert response.usage.pricing == expected
    refute Map.has_key?(response.usage, :total_cost)

    assert_receive {:telemetry_event, [:req_llm, :token_usage], %{tokens: %{pricing: ^expected}},
                    %{mode: :stream}}
  end
end

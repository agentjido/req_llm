defmodule ReqLLM.BillingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Billing

  test "legacy cache rates price only cached input and unresolved rates give no price" do
    counts = %{input_tokens: 4, output_tokens: 0, cache_read_tokens: 4}

    for id <- ["token.cache", "token.cache.one", "token.cache_read"] do
      rate = %{id: id, kind: "token", rate: 1.0, per: 1}
      model = %LLMDB.Model{provider: :test, id: "m", pricing: %{components: [rate]}}
      assert {:ok, %{total: 4.0}} = Billing.calculate(counts, model)
    end

    unknown = %{
      kind: "future",
      id: "new.meter",
      rate: 1.0,
      per: 1,
      applies_when: %{service_tier: "priority"}
    }

    model = %LLMDB.Model{provider: :test, id: "m", pricing: %{components: [unknown]}}
    assert {:ok, nil} = Billing.calculate_with_diagnostics(counts, model)
  end

  test "direct billing and normalized usage preserve their different input precedence" do
    model = %LLMDB.Model{
      provider: :test,
      id: "precedence",
      pricing: %{components: [%{id: "token.input", kind: "token", per: 1, rate: 1.0}]}
    }

    raw = %{input: 10, input_tokens: 20, output_tokens: 0}
    assert {:ok, %{total: 20.0}} = Billing.calculate(raw, model)
    assert {:ok, %{total: 10.0}} = Billing.calculate(ReqLLM.Usage.normalize(raw), model)

    assert {:ok, nil} = Billing.calculate(%{output_tokens: 0}, model)
    assert {:ok, %{total: total}} = Billing.calculate(%{input_tokens: 0, output_tokens: 0}, model)
    assert total == 0
  end

  test "returns nil when components are empty" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{components: []},
      cost: %{input: 1.0, output: 2.0}
    }

    usage = %{
      input: 1_000_000,
      output: 500_000,
      input_tokens: 1_000_000,
      output_tokens: 500_000
    }

    assert {:ok, nil} = Billing.calculate(usage, model)
  end

  test "reports unknown when a used component has no rate" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.0},
          %{id: "token.output", kind: "token", per: 1_000_000}
        ]
      }
    }

    usage = %{
      input: 1_000_000,
      output: 1_000_000,
      input_tokens: 1_000_000,
      output_tokens: 1_000_000
    }

    assert {:ok, nil} = Billing.calculate(usage, model)
  end

  test "reports unknown for unsupported component kinds" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        components: [
          %{id: "request.base", kind: "request", per: 1, rate: 1.0}
        ]
      }
    }

    usage = %{input_tokens: 0, output_tokens: 0}

    assert {:ok, nil} = Billing.calculate(usage, model)
  end

  test "calculates tool costs with string keys" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        "components" => [
          %{
            "id" => "tool.web_search",
            "kind" => "tool",
            "tool" => "web_search",
            "unit" => "query",
            "per" => 1,
            "rate" => 0.5
          }
        ]
      }
    }

    usage = %{
      "input_tokens" => 0,
      "output_tokens" => 0,
      "tool_usage" => %{"web_search" => %{"count" => 2, "unit" => "query"}}
    }

    assert {:ok, cost} = Billing.calculate(usage, model)
    assert cost.tools == 1.0
    assert cost.total == 1.0
  end

  test "reports unknown when tool unit mismatches" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        components: [
          %{
            id: "tool.web_search",
            kind: "tool",
            tool: :web_search,
            unit: :query,
            per: 1,
            rate: 1.0
          }
        ]
      }
    }

    usage = %{
      input_tokens: 0,
      output_tokens: 0,
      tool_usage: %{web_search: %{count: 3, unit: :source}}
    }

    assert {:ok, nil} = Billing.calculate(usage, model)
  end

  test "subtracts cached tokens from input when input includes cached tokens" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.0},
          %{id: "token.cache_read", kind: "token", per: 1_000_000, rate: 0.1},
          %{id: "token.cache_write", kind: "token", per: 1_000_000, rate: 0.2}
        ]
      }
    }

    usage = %{
      input_tokens: 1_000,
      output_tokens: 0,
      cached_tokens: 200,
      cache_creation_tokens: 100,
      input_includes_cached: true
    }

    assert {:ok, cost} = Billing.calculate(usage, model)
    assert cost.tokens == 0.00074
    assert cost.total == 0.00074
  end

  test "calculates reasoning_cost separately when token.reasoning component exists" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.0},
          %{id: "token.output", kind: "token", per: 1_000_000, rate: 2.0},
          %{id: "token.reasoning", kind: "token", per: 1_000_000, rate: 3.0}
        ]
      }
    }

    usage = %{
      input_tokens: 1_000_000,
      output_tokens: 500_000,
      reasoning_tokens: 200_000
    }

    assert {:ok, cost} = Billing.calculate(usage, model)
    assert cost.input_cost == 1.0
    assert cost.output_cost == 1.6
    assert cost.reasoning_cost == 0.6
    assert cost.total == 2.6
  end

  test "uses the standard pricing tier when input_tokens is at the threshold" do
    assert {:ok, cost} = tier_cost(200_000)
    assert cost.input_cost == 0.23875
    assert cost.output_cost == 0.5
    assert cost.total == 0.73875

    assert Enum.map(cost.line_items, & &1.id) == [
             "token.input.standard_context",
             "token.output.standard_context",
             "token.cache_read.standard_context"
           ]
  end

  test "uses the long-context pricing tier when input_tokens exceeds the threshold" do
    assert {:ok, cost} = tier_cost(250_000)
    assert cost.input_cost == 0.6025
    assert cost.output_cost == 0.75
    assert cost.total == 1.3525

    assert Enum.map(cost.line_items, & &1.id) == [
             "token.input.long_context",
             "token.output.long_context",
             "token.cache_read.long_context"
           ]
  end

  test "one extra input token switches all three rates to long context" do
    assert {:ok, cost} = tier_cost(200_001)

    assert Enum.map(cost.line_items, & &1.id) == [
             "token.input.long_context",
             "token.output.long_context",
             "token.cache_read.long_context"
           ]
  end

  defp tier_cost(input_tokens) do
    components = [
      tier("token.input.standard_context", 1.25, lte: 200_000),
      tier("token.input.long_context", 2.5, gt: 200_000),
      tier("token.output.standard_context", 10.0, lte: 200_000),
      tier("token.output.long_context", 15.0, gt: 200_000),
      tier("token.cache_read.standard_context", 0.125, lte: 200_000),
      tier("token.cache_read.long_context", 0.25, gt: 200_000)
    ]

    model = %LLMDB.Model{provider: :test, id: "m1", pricing: %{components: components}}

    usage = %{
      input_tokens: input_tokens,
      output_tokens: 50_000,
      cached_tokens: 10_000,
      input_includes_cached: true
    }

    Billing.calculate(usage, model)
  end

  defp tier(id, rate, bounds) do
    %{
      id: id,
      kind: "token",
      per: 1_000_000,
      rate: rate,
      applies_when: %{input_tokens: Map.new(bounds)}
    }
  end

  test "reasoning_cost is zero when no reasoning tokens" do
    model = %LLMDB.Model{
      provider: :test,
      id: "m1",
      pricing: %{
        components: [
          %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.0},
          %{id: "token.output", kind: "token", per: 1_000_000, rate: 2.0}
        ]
      }
    }

    usage = %{
      input_tokens: 1_000_000,
      output_tokens: 500_000
    }

    assert {:ok, cost} = Billing.calculate(usage, model)
    assert cost.input_cost == 1.0
    assert cost.output_cost == 1.0
    assert cost.reasoning_cost == 0.0
    assert cost.total == 2.0
  end
end

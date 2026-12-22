defmodule ReqLLM.Billing.UnsupportedComponentsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Billing

  @input %{id: "token.input", kind: "token", per: 1_000_000, rate: 2.0}
  @output %{id: "token.output", kind: "token", per: 1_000_000, rate: 4.0}
  @usage %{input_tokens: 1_000_000, output_tokens: 500_000}

  test "prices the token components used as the control case" do
    assert {:ok, %{input_cost: 2.0, output_cost: 2.0, total: 4.0}} =
             Billing.calculate(@usage, model([@input, @output]))
  end

  test "returns no cost without a model" do
    assert Billing.calculate_with_diagnostics(@usage, nil) == {:ok, nil}
    assert Billing.calculate(@usage, nil) == {:ok, nil}
  end

  test "returns no cost for a selection context that is not a map or keyword list" do
    assert {:ok, nil} = Billing.calculate(@usage, model([@input, @output]), "standard")
  end

  test "returns no cost for modifiers it cannot apply safely" do
    for modifier <- [
          %{id: "discount.batch", applies_to: ["token.input"]},
          %{id: "pricing.batch"},
          %{id: "discount.batch", multiplier: 0.5, applies_to: [:token_input]},
          %{id: "discount.batch", multiplier: 0.5, applies_to: ["*"]}
        ] do
      assert {:ok, nil} = Billing.calculate(@usage, model([@input, @output, modifier])),
             "expected no cost with #{inspect(modifier)}"
    end
  end

  test "returns no cost for a rate component without a kind" do
    assert {:ok, nil} =
             Billing.calculate(
               @usage,
               model([@input, @output, %{id: "flat.fee", per: 1, rate: 1.0}])
             )
  end

  test "returns no cost when cache write TTL groups do not match the cache write count" do
    components = [
      @input,
      @output,
      %{id: "token.cache_write", kind: "token", per: 1_000_000, rate: 3.0}
    ]

    usage = Map.put(@usage, :cache_write_tokens, 100)

    for groups <- [%{"5m" => 40}, [{"5m", 100}], %{"5m" => -100, "1h" => 200}] do
      assert {:ok, nil} =
               Billing.calculate(
                 Map.put(usage, :cache_write_tokens_by_ttl, groups),
                 model(components)
               ),
             "expected no cost with #{inspect(groups)}"
    end
  end

  defp model(components) do
    %LLMDB.Model{provider: :test, id: "billing-probe", pricing: %{components: components}}
  end
end

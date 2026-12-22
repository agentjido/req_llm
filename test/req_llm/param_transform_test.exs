defmodule ReqLLM.ParamTransformTest do
  use ExUnit.Case, async: true

  alias ReqLLM.ParamTransform

  describe "apply/2" do
    test "drops and renames options, collecting warnings newest first" do
      steps = [
        {:drop, :temperature, "Temperature not supported"},
        {:rename, :max_tokens, :max_completion_tokens, "Renamed for reasoning model"}
      ]

      assert ParamTransform.apply([temperature: 0.5, max_tokens: 100], steps) ==
               {[max_completion_tokens: 100],
                ["Renamed for reasoning model", "Temperature not supported"]}
    end

    test "skips steps for absent keys and nil messages" do
      steps = [
        {:drop, :top_k, "dropped"},
        {:rename, :max_tokens, :max_completion_tokens, "renamed"},
        {:transform, :seed, &(&1 + 1), "transformed"},
        {:set_default, :n, 1, nil}
      ]

      assert ParamTransform.apply([seed: nil], [{:drop, :seed, nil}]) == {[], []}
      assert ParamTransform.apply([], steps) == {[n: 1], []}
    end

    test "set_default keeps an existing value" do
      assert ParamTransform.apply([n: 3], [{:set_default, :n, 1, "defaulted"}]) == {[n: 3], []}
    end

    test "transform rewrites an existing value" do
      assert ParamTransform.apply([seed: 1], [{:transform, :seed, &(&1 * 10), "scaled"}]) ==
               {[seed: 10], ["scaled"]}
    end

    test "enforce_constant handles missing, matching and mismatching values" do
      step = fn mode ->
        {:enforce_constant, :temperature, 1.0, mode, "temperature must be 1.0"}
      end

      assert ParamTransform.apply([], [step.(:fix)]) == {[], []}
      assert ParamTransform.apply([temperature: 1.0], [step.(:fix)]) == {[temperature: 1.0], []}

      assert ParamTransform.apply([temperature: 0.2], [step.(:fix)]) ==
               {[temperature: 1.0], ["temperature must be 1.0"]}

      assert ParamTransform.apply([temperature: 0.2, seed: 1], [step.(:drop)]) ==
               {[seed: 1], ["temperature must be 1.0"]}

      assert ParamTransform.apply([temperature: 0.2], [step.(:error)]) ==
               {[temperature: 0.2], ["temperature must be 1.0"]}
    end

    test "validate reports a message only for present values that fail the check" do
      step = {:validate, :n, &(is_integer(&1) and &1 > 0), "n must be positive"}

      assert ParamTransform.apply([], [step]) == {[], []}
      assert ParamTransform.apply([n: 2], [step]) == {[n: 2], []}
      assert ParamTransform.apply([n: 0], [step]) == {[n: 0], ["n must be positive"]}
    end
  end
end

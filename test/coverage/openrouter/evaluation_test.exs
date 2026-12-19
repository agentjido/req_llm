defmodule ReqLLM.Coverage.OpenRouter.EvaluationTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Test.{CompatibilityScenario, ModelMatrix}

  @moduletag :coverage
  @moduletag provider: :openrouter, category: :evaluate

  for spec <- ModelMatrix.models_for_provider(:openrouter, operation: :evaluate) do
    @spec_name spec
    @tag model: spec |> String.split(":", parts: 2) |> List.last()
    @tag ReqLLM.Test.CompatibilityScenario.tag!(:evaluate_basic)
    test "#{spec} returns a boolean decision" do
      questions = %{late: %{type: :boolean, instructions: "Is the delivery late?"}}

      assert {:ok, result} =
               ReqLLM.evaluate(@spec_name, "The delivery is late.", questions,
                 fixture: CompatibilityScenario.fixture!(:evaluate_basic)
               )

      assert result.provider_meta.operation == :evaluate
      assert %{"late" => %{"type" => "boolean", "probability" => p}} = result.object
      assert is_number(p) and p >= 0 and p <= 1
    end
  end
end

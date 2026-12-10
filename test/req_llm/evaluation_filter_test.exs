defmodule ReqLLM.EvaluationFilterTest do
  use ExUnit.Case, async: false

  test "evaluation discovery and lookup use the catalog offers available to the app" do
    if ReqLLM.Test.CatalogFixture.installed_models?() do
      assert "openrouter:typesafe/jev-1.13" in ReqLLM.evaluation_models()
      assert "openai:gpt-6-luna" in ReqLLM.evaluation_models()
      assert {:ok, %{id: "typesafe/jev-1.13"}} = LLMDB.model("openrouter:typesafe/jev-1.13")
      assert {:ok, %{id: "gpt-6-luna"}} = LLMDB.model("openai:gpt-6-luna")
    else
      assert_legacy_filter()
    end
  end

  defp assert_legacy_filter do
    ReqLLM.Test.CatalogFilter.allow_legacy_providers!([:typesafe])

    assert ReqLLM.evaluation_models() == [
             "typesafe:jev-1.13.0",
             "typesafe:jev-latest",
             "typesafe:jev-preview"
           ]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             ReqLLM.evaluate(
               "openrouter:typesafe/jev-1.13",
               "text",
               %{urgent: %{type: :boolean, instructions: "Is this urgent?"}},
               req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
             )

    assert message =~ "unavailable under the current catalog filter"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: openai_message}} =
             ReqLLM.evaluate(
               "openai:gpt-6-luna",
               "text",
               %{urgent: %{type: :boolean, instructions: "Is this urgent?"}},
               req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
             )

    assert openai_message =~ "unavailable under the current catalog filter"
  end
end

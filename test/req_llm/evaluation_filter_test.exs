defmodule ReqLLM.EvaluationFilterTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Test.AzureEvaluation
  alias ReqLLM.Test.CatalogFilter

  @offers [
    {"openrouter:typesafe/jev-1.13", "typesafe/jev-1.13"},
    {"openai:gpt-6-luna", "gpt-6-luna"}
  ]

  setup_all do
    {:ok, catalog: CatalogFilter.restrict_legacy_catalog!([:typesafe])}
  end

  test "rejects an unavailable Azure offer even when the Azure adapter is installed", %{
    catalog: catalog
  } do
    expected =
      case catalog do
        :installed -> "Unknown evaluation model"
        :filtered -> "unavailable under the current catalog filter"
      end

    refute "azure:microsoft-decision-1" in ReqLLM.evaluation_models()

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             ReqLLM.evaluate(
               "azure:microsoft-decision-1",
               "text",
               AzureEvaluation.questions(),
               AzureEvaluation.no_http_options()
             )

    assert message =~ expected
  end

  test "evaluation discovery and lookup use the catalog offers available to the app", %{
    catalog: catalog
  } do
    case catalog do
      :installed ->
        for {offer, id} <- @offers do
          assert offer in ReqLLM.evaluation_models()
          assert {:ok, %{id: ^id}} = LLMDB.model(offer)
        end

      :filtered ->
        assert ReqLLM.evaluation_models() == [
                 "typesafe:jev-1.13.0",
                 "typesafe:jev-latest",
                 "typesafe:jev-preview"
               ]

        for {offer, _id} <- @offers do
          assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
                   ReqLLM.evaluate(
                     offer,
                     "text",
                     %{urgent: %{type: :boolean, instructions: "Is this urgent?"}},
                     http_options: [
                       adapter: fn _req -> flunk("unexpected HTTP request for #{offer}") end
                     ]
                   )

          assert message =~ "unavailable under the current catalog filter"
        end
    end
  end
end

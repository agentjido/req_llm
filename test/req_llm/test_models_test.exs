defmodule ReqLLM.Test.ModelsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Test.Models

  for {role, spec} <- Models.all() do
    test "#{role} resolves to a catalog model with the required capability" do
      spec = unquote(spec)

      assert {:ok, model} = LLMDB.model(spec),
             "Update #{unquote(role)} in ReqLLM.Test.Models: #{spec} is missing from LLMDB"

      refute model.catalog_only
      assert_capability(unquote(role), model)
    end
  end

  defp assert_capability(:openai_image_generation, model) do
    assert {:ok, _} = ReqLLM.Images.validate_model(model)
  end

  defp assert_capability(_role, model) do
    assert get_in(model.capabilities, [:json, :schema]) == true
  end
end

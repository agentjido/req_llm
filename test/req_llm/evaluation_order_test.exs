defmodule ReqLLM.EvaluationOrderTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Response

  test "preserves explicitly ordered System One Choice criteria in the request JSON" do
    criteria = Jason.OrderedObject.new([{"z_billing", "Billing"}, {"a_support", "Support"}])
    questions = %{department: %{type: :choice, instructions: "Which team?", criteria: criteria}}

    adapter = fn req ->
      body = IO.iodata_to_binary(req.body)

      assert body =~ ~s("criteria":{"z_billing":"Billing","a_support":"Support"})

      HTTPTest.json(%{
        "model" => "jev-latest",
        "answers" => %{"department" => %{"type" => "choice", "choice" => "z_billing"}},
        "usage" => %{}
      })
    end

    assert {:ok, %Response{object: %{"department" => %{"choice" => "z_billing"}}}} =
             ReqLLM.evaluate("typesafe:jev-latest", "Please refund me", questions,
               api_key: "fixture-only",
               http_options: [adapter: adapter]
             )
  end
end

defmodule ReqLLM.RoutingContractTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Router.Request

  @moduletag requirement: "req_llm.routing.I1"

  @tag scenario: "inline"
  test "inline maps carry the wire ID even without a catalog entry" do
    model = %{provider: :openai, id: "custom/chat:blue", provider_model_id: "wire-42"}

    for input <- [
          model,
          %{"provider" => "openai", "id" => model.id, "provider_model_id" => "wire-42"}
        ] do
      assert {:ok,
              %LLMDB.Model{
                provider: :openai,
                id: "custom/chat:blue",
                provider_model_id: "wire-42"
              }} =
               ReqLLM.model(input)
    end
  end

  @tag scenario: "isolation"
  test "only application routing data and normalized messages reach the router" do
    routing = %{"tenant" => "a", "nested" => %{region: :west}}
    opts = [routing_context: routing, system_prompt: "be brief", api_key: "test-only-private"]
    assert {:ok, request} = Request.new("hello", opts)
    assert %{context: %ReqLLM.Context{} = context, routing_context: ^routing} = request
    assert Map.from_struct(request) == %{context: context, routing_context: routing}
    assert Enum.map(context.messages, & &1.role) == [:system, :user]
    refute inspect(request) =~ "test-only-private"
    assert {:ok, %Request{routing_context: empty}} = Request.new("hello")
    assert empty == %{}
  end

  @tag scenario: "invalid"
  test "invalid routing data does not silently select a model" do
    assert {:error, error} = Request.new("hello", routing_context: [tenant: "a"])
    assert Exception.message(error) =~ "routing_context"
  end
end

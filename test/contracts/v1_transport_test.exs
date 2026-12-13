defmodule ReqLLM.V1TransportTest do
  use ExUnit.Case, async: true

  alias ReqLLM.TestSupport.V1API
  @moduletag contract: :public_api

  test "all V1 declarations outside the reviewed migration lists remain available" do
    baseline = V1API.baseline()
    changes = V1API.transport_changes()
    protected = MapSet.new(V1API.applications())
    assert map_size(baseline) == 1975
    assert Enum.frequencies_by(changes, &elem(&1, 0)) == %{missing: 194, required: 3}
    assert length(Enum.uniq(changes)) == 197

    assert length(Enum.uniq(V1API.tooling_removals())) == 8

    for {issue, {module, _, _} = key} <- changes ++ V1API.tooling_removals() do
      refute module == "ReqLLM"
      refute MapSet.member?(protected, key)
      if issue == :missing, do: assert(baseline[key] in [:public, :required, :optional])
    end

    current = V1API.checkout_inventory()
    assert MapSet.size(V1API.application_facade()) == 83
    assert V1API.facade(current) == V1API.application_facade()
    differences = V1API.differences(baseline, current, Map.new(V1API.exceptions()))
    assert V1API.release_errors(differences) == []
  end

  test "a change to an arity, visibility or the required callback set fails review" do
    [first | rest] = V1API.transport_changes() ++ V1API.tooling_removals()

    for extra <- [
          {:missing, {"ReqLLM.Providers.OpenAI", :function, "attach/4"}},
          {:hidden, {"ReqLLM.Providers.OpenAI", :function, "attach/3"}},
          {:required, {"ReqLLM.Provider", :callback, "build_body/4"}},
          {:missing, {"ReqLLM", :function, "generate_text/3"}}
        ] do
      assert V1API.release_errors([extra | rest]) == [unexpected: extra, stale: first]
    end
  end
end

defmodule ReqLLM.V1ApplicationAPITest do
  use ExUnit.Case, async: true

  alias ReqLLM.TestSupport.V1API

  @moduletag contract: :public_api
  @external_resource Path.join(__DIR__, "v1_application_api.txt")
  @external_resource Path.join(__DIR__, "v1_deprecated.txt")

  test "the V1.32.0 application API and the replacements remain public" do
    protected = V1API.applications()
    rows = V1API.exceptions()
    exceptions = Map.new(rows)
    assert length(Enum.uniq_by(protected, &elem(&1, 0))) == 31
    assert length(protected) == 399
    assert length(Enum.uniq(protected)) == 399
    assert length(rows) == 25
    assert map_size(exceptions) == 25
    assert Enum.all?(protected, &(not Map.has_key?(exceptions, &1)))

    required = Enum.uniq(protected ++ Map.values(exceptions))
    current = V1API.application_inventory(required)
    assert Enum.reject(required, &(current[&1] == :public)) == []
  end

  test "only the exact V1 deprecated function may disappear" do
    old = {"Example", :function, "old/1"}
    other = {"Example", :function, "old/2"}
    callback = {"Example", :callback, "old/1"}
    replacement = {"Example", :function, "new/1"}
    v1 = %{old => :deprecated, other => :public, callback => :optional}
    allowed = %{old => replacement}
    v2 = %{replacement => :public, other => :public, callback => :optional}

    assert V1API.differences(v1, v2, allowed) == []
    assert V1API.differences(v1, Map.delete(v2, other), allowed) == [missing: other]
    assert V1API.differences(v1, Map.put(v2, other, :hidden), allowed) == [hidden: other]

    assert V1API.differences(v1, Map.put(v2, callback, :required), allowed) == [
             required: callback
           ]

    assert V1API.differences(v1, Map.delete(v2, replacement), allowed) == [
             replacement: replacement
           ]

    assert V1API.differences(v1, v2, %{}) == [missing: old]
    assert V1API.differences(Map.put(v1, old, :public), v2, allowed) == [missing: old]

    function_only = v2 |> Map.delete(callback) |> Map.put(old, :public)
    assert V1API.differences(v1, function_only, allowed) == [missing: callback]
  end
end

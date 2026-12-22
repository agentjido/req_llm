defmodule ReqLLM.SchemaTypeMappingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Schema

  describe "to_json/1 for Zoi schemas" do
    test "keeps descriptions on map and any fields and converts tuple and literal fields" do
      json =
        Schema.to_json(
          Zoi.map(%{
            meta: Zoi.map(description: "Free-form metadata"),
            value: Zoi.any(description: "Any value"),
            pair: Zoi.tuple({Zoi.string()}),
            kind: Zoi.literal("point")
          })
        )

      assert json["properties"]["meta"] == %{
               "type" => "object",
               "description" => "Free-form metadata"
             }

      assert json["properties"]["value"] == %{"description" => "Any value"}

      assert json["properties"]["pair"] == %{
               "type" => "array",
               "prefixItems" => [%{"type" => "string"}]
             }

      assert json["properties"]["kind"] == %{"const" => "point"}
    end
  end

  describe "to_json/1 for NimbleOptions :in types" do
    test "enumerates enumerable structs such as ranges of dates" do
      json = Schema.to_json(day: [type: {:in, Date.range(~D[2024-01-01], ~D[2024-01-02])}])

      assert json["properties"]["day"] == %{
               "type" => "string",
               "enum" => [~D[2024-01-01], ~D[2024-01-02]]
             }
    end

    test "falls back to a plain string for structs that are not enumerable" do
      json = Schema.to_json(uri: [type: {:in, %URI{}}, doc: "Endpoint"])

      assert json["properties"]["uri"] == %{"type" => "string", "description" => "Endpoint"}
    end
  end

  describe "validate/2 with Zoi schemas" do
    test "returns keyword list results unchanged" do
      assert Schema.validate([count: 1], Zoi.keyword(count: Zoi.integer())) == {:ok, [count: 1]}
    end

    test "reports root-level errors without a path prefix" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :schema_validation_failed} = error} =
               Schema.validate("not a map", Zoi.map(%{name: Zoi.string()}))

      assert error.reason == "invalid type: expected map"
    end
  end

  describe "apply_property_ordering/1" do
    test "skips ordering entries that have no matching property" do
      result =
        Schema.apply_property_ordering(%{
          "type" => "object",
          "properties" => %{"a" => %{"type" => "string"}, "b" => %{"type" => "integer"}},
          "propertyOrdering" => ["b", "missing", "a"]
        })

      assert %Jason.OrderedObject{values: values} = result["properties"]
      assert values == [{"b", %{"type" => "integer"}}, {"a", %{"type" => "string"}}]
      refute Map.has_key?(result, "propertyOrdering")
    end
  end

  describe "to_anthropic_format/1 provider options" do
    test "converts nested keyword options to string-keyed maps" do
      tool =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Lookup",
          callback: fn args -> {:ok, args} end,
          provider_options: [
            anthropic: [
              cache_control: [type: "ephemeral"],
              examples: [[input: "a"], [input: "b"]],
              extra: %{1 => "one", "kept" => [1, 2]}
            ]
          ]
        )

      formatted = Schema.to_anthropic_format(tool)

      assert formatted["cache_control"] == %{"type" => "ephemeral"}
      assert formatted["examples"] == [%{"input" => "a"}, %{"input" => "b"}]
      assert formatted["extra"] == %{"1" => "one", "kept" => [1, 2]}
      assert formatted["name"] == "lookup"
    end
  end
end

defmodule ReqLLM.ToolInputNormalizationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Tool

  defp tool!(parameter_schema) do
    Tool.new!(
      name: "normalization_probe",
      description: "Echoes validated input",
      parameter_schema: parameter_schema,
      callback: fn args -> {:ok, args} end
    )
  end

  describe "new/1" do
    test "returns the schema compilation error for an invalid keyword schema" do
      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_schema, reason: reason}} =
               Tool.new(
                 name: "bad_schema",
                 description: "Bad schema",
                 parameter_schema: [foo: [type: :not_a_type]],
                 callback: fn args -> {:ok, args} end
               )

      assert reason =~ "unknown type :not_a_type"
    end

    test "stores provider_options that are neither a map nor a keyword list as an empty map" do
      tool =
        Tool.new!(
          name: "opts",
          description: "Opts",
          callback: fn args -> {:ok, args} end,
          provider_options: "invalid"
        )

      assert tool.provider_options == %{}
    end
  end

  describe "provider_options/2" do
    test "returns an empty map for provider names that are not existing atoms" do
      unknown = "provider_#{System.unique_integer([:positive])}"
      tool = tool!([])

      assert Tool.provider_options(%{tool | provider_options: [openai: [strict: true]]}, unknown) ==
               %{}

      assert Tool.provider_options(
               %{tool | provider_options: %{openai: %{strict: true}}},
               unknown
             ) ==
               %{}
    end
  end

  describe "input key normalization" do
    test "drops keys that are neither strings nor atoms" do
      tool = tool!(name: [type: :string, required: true])

      assert Tool.validate_input(tool, %{1 => "ignored", "name" => "Ada"}) ==
               {:ok, %{name: "Ada"}}
    end

    test "normalizes a :map field using its nested :keys schema" do
      tool = tool!(settings: [type: :map, keys: [mode: [type: :string, required: true]]])

      assert {:ok, validated} = Tool.execute(tool, %{"settings" => %{"mode" => "fast"}})
      assert validated[:settings] == %{mode: "fast"}
    end

    test "atomizes known keys of an {:map, :atom, value} field and keeps atom keys" do
      tool = tool!(flags: [type: {:map, :atom, :boolean}, required: true])

      assert {:ok, validated} =
               Tool.execute(tool, %{"flags" => %{"enabled" => true, strict: false}})

      assert validated[:flags] == %{enabled: true, strict: false}
    end

    test "keeps string keys of an {:map, :string, value} field" do
      tool = tool!(counts: [type: {:map, :string, :integer}, required: true])

      assert {:ok, validated} = Tool.execute(tool, %{"counts" => %{"a" => 1}})
      assert validated[:counts] == %{"a" => 1}
    end

    test "atomizes known keys in generic :map values recursively, through nested maps and lists" do
      tool = tool!(payload: [type: :map, required: true])

      input = %{"payload" => %{"enabled" => %{"value" => [%{"name" => 1}]}, strict: true}}

      assert {:ok, validated} = Tool.execute(tool, input)
      assert validated[:payload] == %{enabled: %{value: [%{name: 1}]}, strict: true}
    end

    test "normalizes {:list, :map} items with generic existing-atom conversion" do
      tool = tool!(items: [type: {:list, :map}, required: true])

      assert {:ok, validated} = Tool.execute(tool, %{"items" => [%{"enabled" => true}]})
      assert validated[:items] == [%{enabled: true}]
    end

    test "rejects non-map items in a {:list, {:map, schema}} field" do
      tool = tool!(items: [type: {:list, {:map, [mode: [type: :string]]}}, required: true])

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :parameter_validation}} =
               Tool.execute(tool, %{"items" => ["not a map"]})
    end

    test "normalizes maps inside nested list item types" do
      tool =
        tool!(
          by_key: [type: {:list, {:map, :atom, :integer}}],
          matrix: [type: {:list, {:list, :map}}],
          options: [type: {:list, {:or, [:string, {:map, [mode: [type: :string]]}]}}],
          pairs: [type: {:list, {:tuple, [:map, :string]}}]
        )

      input = %{
        "by_key" => [%{"count" => 1}],
        "matrix" => [[%{"enabled" => true}]],
        "options" => ["plain", %{"mode" => "x"}],
        "pairs" => [{%{"enabled" => true}, "ok"}]
      }

      assert {:ok, validated} = Tool.execute(tool, input)
      assert validated[:by_key] == [%{count: 1}]
      assert validated[:matrix] == [[%{enabled: true}]]
      assert validated[:options] == ["plain", %{mode: "x"}]
      assert validated[:pairs] == [{%{enabled: true}, "ok"}]
    end

    test "rejects tuples with more elements than the tuple type declares" do
      tool =
        tool!(
          pair: [type: {:tuple, [:map, :string]}],
          pairs: [type: {:list, {:tuple, [:string]}}]
        )

      assert {:error, %ReqLLM.Error.Validation.Error{}} =
               Tool.execute(tool, %{"pair" => {%{"enabled" => true}, "ok", "extra"}})

      assert {:error, %ReqLLM.Error.Validation.Error{}} =
               Tool.execute(tool, %{"pairs" => [{"ok", "extra"}]})
    end
  end
end

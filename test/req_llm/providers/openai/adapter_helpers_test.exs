defmodule ReqLLM.Providers.OpenAI.AdapterHelpersTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  describe "translate_tool_choice_format/1" do
    test "translates string-keyed named tool choices to the function format" do
      body = %{"tool_choice" => %{"type" => "tool", "name" => "lookup"}}

      assert AdapterHelpers.translate_tool_choice_format(body) == %{
               "tool_choice" => %{"type" => "function", "function" => %{"name" => "lookup"}}
             }
    end

    test "leaves other choices and bodies without a choice unchanged" do
      assert AdapterHelpers.translate_tool_choice_format(%{tool_choice: "auto"}) == %{
               tool_choice: "auto"
             }

      assert AdapterHelpers.translate_tool_choice_format(%{"messages" => []}) == %{
               "messages" => []
             }
    end
  end

  describe "add_strict_to_tools/1" do
    test "closes strict schemas, keeps strict functions without parameters and leaves loose tools alone" do
      open_schema = %{"type" => "object", "properties" => %{"q" => %{"type" => "string"}}}
      bare = %{"type" => "function", "function" => %{"name" => "ping", "strict" => true}}

      loose = %{
        "type" => "function",
        "function" => %{"name" => "pong", "parameters" => open_schema}
      }

      strict = %{
        "type" => "function",
        "function" => %{"name" => "find", "strict" => true, "parameters" => open_schema}
      }

      assert %{tools: [^bare, ^loose, %{"function" => function}]} =
               AdapterHelpers.add_strict_to_tools(%{tools: [bare, loose, strict]})

      assert function["name"] == "find"

      assert function["parameters"] == %{
               "type" => "object",
               "properties" => %{"q" => %{"type" => "string"}},
               "required" => ["q"],
               "additionalProperties" => false
             }
    end

    test "preserves atom keys around strict tool parameters and closes nested object schemas" do
      parameters = %{
        type: "object",
        properties: %{
          rows: %{
            type: "array",
            items: %{type: "object", properties: %{title: %{type: "string"}}}
          }
        }
      }

      strict = %{
        type: "function",
        function: %{name: "rows", strict: true, parameters: parameters}
      }

      loose = put_in(strict, [:function, :strict], false)
      body = %{tools: [loose, strict, %{type: "web_search"}], model: "test"}
      result = AdapterHelpers.add_strict_to_tools(body)

      assert [
               ^loose,
               %{function: %{name: "rows", strict: true, parameters: params}},
               %{type: "web_search"}
             ] = result.tools

      assert result.model == "test"
      schema = params |> Jason.encode!() |> Jason.decode!()
      assert %{"required" => ["rows"], "additionalProperties" => false} = schema

      assert %{"required" => ["title"], "additionalProperties" => false} =
               get_in(schema, ["properties", "rows", "items"])

      assert AdapterHelpers.add_strict_to_tools(result) == result
    end

    test "accepts string-keyed bodies and mixed keys without adding duplicate fields" do
      parameters = %{"type" => "object", "properties" => %{"x" => %{"type" => "integer"}}}

      for function <- [
            %{"strict" => true, "parameters" => parameters},
            %{strict: true, parameters: parameters}
          ] do
        body = %{"tools" => [%{"function" => function}]}
        assert %{"tools" => [%{"function" => updated}]} = AdapterHelpers.add_strict_to_tools(body)
        assert Map.keys(function) == Map.keys(updated)

        assert %{"required" => ["x"], "additionalProperties" => false} =
                 updated[:parameters] || updated["parameters"]
      end
    end

    test "returns bodies without a tool list unchanged" do
      assert AdapterHelpers.add_strict_to_tools(%{tools: nil}) == %{tools: nil}
      assert AdapterHelpers.add_strict_to_tools(%{}) == %{}
    end
  end

  describe "enforce_strict_recursive/1" do
    test "returns boolean and non-map schemas unchanged" do
      for schema <- [true, false, nil, ["string"]] do
        assert AdapterHelpers.enforce_strict_recursive(schema) == schema
      end
    end
  end

  describe "model family predicates" do
    test "classify snapshots the same as their base model" do
      assert AdapterHelpers.gpt6_model?("gpt-6-sol-2026-03-01")
      assert AdapterHelpers.gpt6_model?("gpt-6-luna-2026-03-01")
      assert AdapterHelpers.gpt6_model?("gpt-6.1-sol-2026-05-01")
      assert AdapterHelpers.gpt6_astra_model?("gpt-6-astra-2026-04-01")
      assert AdapterHelpers.gpt63_astra_model?("gpt-6.3-astra-2026-09-01")
      assert AdapterHelpers.gpt6_model?("gpt-6.3-astra-2026-09-01")
      refute AdapterHelpers.gpt6_model?("gpt-6.2-sol")
    end

    test "require reasoning only for GPT-6.1 Sol and Astra models" do
      assert AdapterHelpers.required_reasoning_model?("gpt-6.1-sol-2026-05-01")
      assert AdapterHelpers.required_reasoning_model?("gpt-6-astra")
      refute AdapterHelpers.required_reasoning_model?("gpt-6-sol")
      refute AdapterHelpers.required_reasoning_model?("gpt-6-luna-2026-03-01")
    end

    test "treat codex-prefixed models as reasoning models" do
      assert AdapterHelpers.codex_model?("codex-mini-latest")
      assert AdapterHelpers.reasoning_model?("codex-mini-latest")
      refute AdapterHelpers.codex_model?(:codex)
    end

    test "route chatgpt-4o-latest to Responses but keep gpt-5-chat-latest a chat model" do
      assert AdapterHelpers.gpt4o_model?("chatgpt-4o-latest")
      assert AdapterHelpers.responses_model?("chatgpt-4o-latest")
      refute AdapterHelpers.gpt5_model?("gpt-5-chat-latest")
      refute AdapterHelpers.reasoning_model?("gpt-5-chat-latest")
    end

    test "reject model IDs that are not strings" do
      for predicate <- [:search_preview_model?, :reasoning_model?, :responses_model?] do
        refute apply(AdapterHelpers, predicate, [nil])
      end
    end
  end

  describe "add_parallel_tool_calls/3" do
    test "prefers the request option over provider options" do
      assert AdapterHelpers.add_parallel_tool_calls(%{}, [parallel_tool_calls: true],
               openai_parallel_tool_calls: false
             ) == %{parallel_tool_calls: true}

      assert AdapterHelpers.add_parallel_tool_calls(%{}, [], parallel_tool_calls: true) == %{
               parallel_tool_calls: true
             }

      assert AdapterHelpers.add_parallel_tool_calls(%{}, [], []) == %{}
    end
  end

  describe "add_response_format/2" do
    test "converts string-keyed keyword schemas and enforces strict mode only when asked" do
      schema = [name: [type: :string, required: true], age: [type: :integer]]

      strict =
        AdapterHelpers.add_response_format(%{},
          response_format: %{
            "type" => "json_schema",
            "json_schema" => %{"name" => "person", "strict" => true, "schema" => schema}
          }
        )

      loose =
        AdapterHelpers.add_response_format(%{"response_format" => "stale"},
          response_format: %{
            "type" => "json_schema",
            "json_schema" => %{"name" => "person", "schema" => schema}
          }
        )

      strict_schema = strict.response_format["json_schema"]["schema"]
      assert strict_schema["additionalProperties"] == false
      assert Enum.sort(strict_schema["required"]) == ["age", "name"]
      assert strict.response_format["json_schema"]["name"] == "person"

      loose_schema = loose.response_format["json_schema"]["schema"]
      assert loose_schema["required"] == ["name"]
      assert loose_schema["properties"]["age"] == %{"type" => "integer"}
      refute Map.has_key?(loose, "response_format")
    end
  end
end

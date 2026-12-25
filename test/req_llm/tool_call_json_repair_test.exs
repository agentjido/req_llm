defmodule ReqLLM.ToolCallJSONRepairTest do
  use ExUnit.Case, async: true

  alias ReqLLM.ToolCall

  defp args_map(arguments, opts \\ []) do
    "call_1"
    |> ToolCall.new("structured_output", arguments)
    |> ToolCall.args_map(opts)
  end

  describe "args_map/2 JSON repair" do
    test "strips a UTF-8 byte order mark before an otherwise broken payload" do
      assert args_map(<<239, 187, 191>> <> ~s({"name":"Ada",})) == %{"name" => "Ada"}
    end

    test "closes unbalanced arrays and objects in nesting order" do
      assert args_map(~s({"items":[1,2)) == %{"items" => [1, 2]}
      assert args_map(~s([{"a":1},{"b":[2)) == [%{"a" => 1}, %{"b" => [2]}]
    end

    test "keeps every element of a truncated payload with earlier closed containers" do
      assert args_map(~s([{"a":[1]},{"b":[2)) == [%{"a" => [1]}, %{"b" => [2]}]
      assert args_map(~s({"a":{"b":1},"c":2)) == %{"a" => %{"b" => 1}, "c" => 2}
    end

    test "keeps commas and closing delimiters inside string values" do
      assert args_map(~s({"note":"a, }","n":1,})) == %{"note" => "a, }", "n" => 1}
    end

    test "extracts an array payload surrounded by prose" do
      assert args_map(~s(Result: [1, 2, 3] as requested)) == [1, 2, 3]
    end

    test "extracts an unterminated array payload after prose" do
      assert args_map(~s(Here you go: [1, 2)) == [1, 2]
    end

    test "ignores delimiters and escaped quotes inside strings" do
      assert args_map(~s({"text":"a \\"[quoted\\" {brace")) == %{"text" => ~s(a "[quoted" {brace)}
    end

    test "honors map options that disable repair" do
      assert args_map(~s({"name":"Ada",}), %{json_repair: false}) == nil
      assert args_map(~s({"name":"Ada",}), %{json_repair: true}) == %{"name" => "Ada"}
    end

    test "returns nil when the arguments are not a string" do
      call = %{ToolCall.new("call_1", "f", "{}") | function: %{name: "f", arguments: nil}}

      assert ToolCall.args_map(call) == nil
    end
  end
end

defmodule ReqLLM.Provider.ObjectExtractionTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Response, ToolCall}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ObjectExtraction, as: Extraction

  @strict [json_repair: false]

  test "the first text rule accepts arrays and falls back to the named tool for missing or invalid text" do
    tool = ToolCall.new("a", "structured_output", ~s({"n":2}))
    image = ContentPart.image_url("https://example.invalid/image")
    data = response([image, ContentPart.text("[1]")], [tool])
    assert Extraction.tool_call_object(data, @strict, text: :first_text_part) == [1]
    assert Extraction.tool_call_object(data, @strict, text: :without_tool_calls) == %{"n" => 2}

    for content <- [[image], "broken"] do
      assert Extraction.tool_call_object(response(content, [tool]), @strict,
               text: :first_text_part
             ) == %{"n" => 2}
    end

    assert is_nil(
             Extraction.tool_call_object(%{data | message: nil}, @strict, text: :first_text_part)
           )
  end

  test "text without calls must contain a JSON object and skips reasoning and scalar values" do
    data =
      response(
        [ContentPart.thinking("{}"), ContentPart.text("1"), ContentPart.text(~s({"ok":true}))],
        []
      )

    assert Extraction.tool_call_object(data, @strict, text: :without_tool_calls) == %{
             "ok" => true
           }

    assert is_nil(Extraction.tool_call_object(data, @strict, pick: :first))
  end

  test "first-call and schema rules never substitute a different tool on parse failure" do
    bad = ToolCall.new("a", "other", "{")
    good = ToolCall.new("b", "structured_output", "{}")
    data = response([ContentPart.thinking("{}"), ContentPart.text("bad")], [bad, good])
    assert Extraction.tool_call_object(data, @strict) == %{}
    assert is_nil(Extraction.tool_call_object(data, @strict, pick: :first))

    assert %{object: nil} =
             Extraction.put_formatted_object(data, @strict, %{"type" => "json_schema"}, :first)
  end

  defp response(content, calls) do
    %Response{
      id: "offline",
      model: "example",
      message: Context.assistant(content, tool_calls: calls),
      context: Context.new()
    }
  end
end

defmodule ReqLLM.ContextMessageBuildersTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ToolCall
  alias ReqLLM.ToolResult

  describe "content-part constructors with keyword options" do
    test "user/2 and system/2 read metadata from keyword options for part lists" do
      parts = [ContentPart.text("Hello")]

      assert %Message{role: :user, content: ^parts, metadata: %{source: "api"}} =
               Context.user(parts, metadata: %{source: "api"})

      assert %Message{role: :system, content: ^parts, metadata: %{version: 2}} =
               Context.system(parts, metadata: %{version: 2})
    end

    test "user/2 and system/2 default metadata to an empty map when the option is absent" do
      parts = [ContentPart.text("Hello")]

      assert Context.user(parts, []).metadata == %{}
      assert Context.system(parts, []).metadata == %{}
    end
  end

  describe "assistant/2 tool call shapes" do
    test "accepts a single ToolCall struct instead of a list" do
      call = ToolCall.new("call_1", "clock", "{}")

      assert %Message{tool_calls: [^call], content: []} = Context.assistant("", tool_calls: call)
    end

    test "accepts a single tuple instead of a list and encodes the input as JSON" do
      message = Context.assistant("Checking", tool_calls: {"weather", %{city: "Paris"}})

      assert [%ContentPart{type: :text, text: "Checking"}] = message.content
      assert [call] = message.tool_calls
      assert ToolCall.name(call) == "weather"
      assert Jason.decode!(ToolCall.args_json(call)) == %{"city" => "Paris"}
      assert is_binary(call.id) and call.id != ""
    end

    test "keeps pre-encoded JSON string input verbatim" do
      message = Context.assistant("", tool_calls: [{"weather", ~s({"city":"Rome"}), id: "c1"}])

      assert [%ToolCall{id: "c1"} = call] = message.tool_calls
      assert ToolCall.args_json(call) == ~s({"city":"Rome"})
    end

    test "accepts atom-keyed maps with :arguments or :input and keeps their ids" do
      message =
        Context.assistant("",
          tool_calls: [
            %{id: "a1", name: "add", arguments: %{a: 1}},
            %{id: "a2", name: "sub", input: %{b: 2}}
          ]
        )

      assert Enum.map(message.tool_calls, & &1.id) == ["a1", "a2"]
      assert Enum.map(message.tool_calls, &ToolCall.name/1) == ["add", "sub"]

      assert Enum.map(message.tool_calls, &Jason.decode!(ToolCall.args_json(&1))) == [
               %{"a" => 1},
               %{"b" => 2}
             ]
    end

    test "generates an id for an atom-keyed :input map without one" do
      message = Context.assistant("", tool_calls: [%{name: "sub", input: %{b: 2}}])

      assert [%ToolCall{id: id}] = message.tool_calls
      assert is_binary(id) and id != ""
    end

    test ~s(accepts string-keyed maps with "arguments" or "input" and generates missing ids) do
      message =
        Context.assistant("",
          tool_calls: [
            %{"id" => "s1", "name" => "add", "arguments" => ~s({"a":1})},
            %{"name" => "sub", "input" => %{"b" => 2}}
          ]
        )

      assert [first, second] = message.tool_calls
      assert first.id == "s1"
      assert ToolCall.args_json(first) == ~s({"a":1})
      assert ToolCall.name(second) == "sub"
      assert is_binary(second.id) and second.id != ""
      assert Jason.decode!(ToolCall.args_json(second)) == %{"b" => 2}
    end

    test "content-part assistant messages also accept tool calls" do
      parts = [ContentPart.text("Working")]
      message = Context.assistant(parts, tool_calls: [{"clock", %{}, id: "c9"}])

      assert message.content == parts
      assert [%ToolCall{id: "c9"}] = message.tool_calls
    end

    test "an empty tool call list is stored as nil" do
      assert Context.assistant("Done", tool_calls: []).tool_calls == nil
    end
  end

  describe "deprecated assistant helpers" do
    test "assistant_with_tools/1 builds an assistant message with no text" do
      call = ToolCall.new("call_1", "clock", "{}")
      message = Function.capture(Context, :assistant_with_tools, 1).([call])

      assert %Message{role: :assistant, content: [], tool_calls: [^call]} = message
    end

    test "assistant_tool_call/2 generates an id and uses empty metadata" do
      message = Function.capture(Context, :assistant_tool_call, 2).("clock", %{tz: "UTC"})

      assert %Message{role: :assistant, metadata: %{}, tool_calls: [call]} = message
      assert ToolCall.name(call) == "clock"
      assert is_binary(call.id) and call.id != ""
      assert Jason.decode!(ToolCall.args_json(call)) == %{"tz" => "UTC"}
    end
  end

  describe "tool_result/2 and tool_result/3" do
    test "encodes a non-text output as JSON and keeps the raw value in metadata" do
      message = Context.tool_result("call_1", %{temp: 72})

      assert %Message{role: :tool, tool_call_id: "call_1", name: nil} = message
      assert [%ContentPart{type: :text, text: text}] = message.content
      assert Jason.decode!(text) == %{"temp" => 72}
      assert ToolResult.output_from_message(message) == %{temp: 72}
    end

    test "uses to_string for scalar outputs" do
      message = Context.tool_result("call_1", "weather", 42)

      assert message.name == "weather"
      assert [%ContentPart{text: "42"}] = message.content
      assert ToolResult.output_from_message(message) == 42
    end

    test "normalizes a named content list, turning strings and other terms into text parts" do
      image = ContentPart.image_url("https://example.com/a.png")
      message = Context.tool_result("call_1", "render", [image, "caption", :done])

      assert %Message{role: :tool, name: "render", tool_call_id: "call_1"} = message

      assert [
               ^image,
               %ContentPart{type: :text, text: "caption"},
               %ContentPart{type: :text, text: "done"}
             ] = message.content
    end

    test "a ToolResult with neither content nor output produces no content" do
      message = Context.tool_result("call_1", %ToolResult{})

      assert message.content == []
      assert message.name == nil
    end

    test "a ToolResult with string output and no content uses the string verbatim" do
      message = Context.tool_result("call_1", "echo", %ToolResult{output: "plain text"})

      assert [%ContentPart{type: :text, text: "plain text"}] = message.content
      assert message.name == "echo"
      assert ToolResult.output_from_message(message) == "plain text"
    end

    test "a ToolResult with binary content prefers the content over the output" do
      message = Context.tool_result("call_1", %ToolResult{content: "summary", output: %{a: 1}})

      assert [%ContentPart{type: :text, text: "summary"}] = message.content
      assert ToolResult.output_from_message(message) == %{a: 1}
    end
  end

  describe "validate!/1" do
    test "raises a validation error naming the failed constraint" do
      context = Context.new([%Message{role: :tool, content: [], tool_call_id: nil}])

      error = assert_raise ReqLLM.Error.Validation.Error, fn -> Context.validate!(context) end

      assert error.tag == :invalid_context
      assert error.reason == "Invalid context: Tool message requires tool_call_id"
    end

    test "rejects assistant tool_calls that are not a list" do
      message = %Message{role: :assistant, content: [], tool_calls: %{}}

      assert Context.validate(Context.new([message])) ==
               {:error, "tool_calls must be a list or nil"}
    end
  end

  describe "Collectable" do
    test "halting a collection discards the collected messages" do
      context = Context.new([Context.user("Hi")])
      {acc, collector} = Collectable.into(context)
      acc = collector.(acc, {:cont, Context.assistant("Hello")})

      assert collector.(acc, :halt) == :ok
    end
  end
end

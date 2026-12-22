defmodule ReqLLM.Provider.DefaultsResponseBuilderTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Provider.Defaults.ResponseBuilder
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @model %LLMDB.Model{provider: :openai, id: "gpt-4o"}

  describe "build_response/3" do
    test "returns an error instead of raising when the context option is missing" do
      assert {:error, %KeyError{key: :context}} =
               ResponseBuilder.build_response([StreamChunk.text("Hi")], %{}, model: @model)
    end

    test "maps provider finish reason strings to canonical atoms" do
      expected = %{
        "stop" => :stop,
        "completed" => :stop,
        "end_turn" => :stop,
        "tool_calls" => :tool_calls,
        "tool_use" => :tool_calls,
        "length" => :length,
        "max_tokens" => :length,
        "max_output_tokens" => :length,
        "content_filter" => :content_filter,
        "cancelled" => :cancelled,
        "incomplete" => :incomplete,
        "something_new" => :unknown
      }

      for {raw, canonical} <- expected do
        {:ok, response} =
          ResponseBuilder.build_response([StreamChunk.text("Hi")], %{finish_reason: raw},
            context: Context.new(),
            model: @model
          )

        assert response.finish_reason == canonical,
               "expected #{inspect(raw)} to become #{inspect(canonical)}"
      end
    end
  end

  describe "normalize_tool_calls/1" do
    test "returns an empty list for non-list input" do
      assert ResponseBuilder.normalize_tool_calls(nil) == []
    end

    test "keeps ToolCall structs and builds structs from atom and string keyed maps" do
      existing = ToolCall.new("call_0", "noop", "{}")

      [kept, from_atoms, from_strings] =
        ResponseBuilder.normalize_tool_calls([
          existing,
          %{id: "call_1", name: "add", arguments: %{a: 1}},
          %{"id" => "call_2", "name" => "sub", "arguments" => ~s({"b":2})}
        ])

      assert kept == existing
      assert {from_atoms.id, ToolCall.name(from_atoms)} == {"call_1", "add"}
      assert Jason.decode!(ToolCall.args_json(from_atoms)) == %{"a" => 1}
      assert {from_strings.id, ToolCall.args_json(from_strings)} == {"call_2", ~s({"b":2})}
      refute ToolCall.builtin?(from_atoms)
      refute ToolCall.builtin?(from_strings)
    end

    test "builds builtin tool calls from flagged maps" do
      [atom_builtin, string_builtin] =
        ResponseBuilder.normalize_tool_calls([
          %{id: "ws_1", name: "web_search", arguments: %{}, builtin?: true},
          %{"id" => "ws_2", "name" => "web_search", "arguments" => "{}", "builtin?" => true}
        ])

      assert ToolCall.builtin?(atom_builtin)
      assert ToolCall.builtin?(string_builtin)
    end

    test "builds tool calls from partial atom maps with empty JSON arguments" do
      [call, builtin] =
        ResponseBuilder.normalize_tool_calls([
          %{id: "call_3", name: "ping"},
          %{id: "ws_3", name: "web_search", builtin?: true}
        ])

      assert {call.id, ToolCall.name(call), ToolCall.args_json(call)} == {"call_3", "ping", "{}"}
      refute ToolCall.builtin?(call)
      assert ToolCall.builtin?(builtin)
    end
  end
end

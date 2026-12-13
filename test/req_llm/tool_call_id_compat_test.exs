defmodule ReqLLM.ToolCallIdCompatTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.ToolCall
  alias ReqLLM.ToolCallIdCompat

  describe "apply_context_with_policy/3 with :sanitize" do
    test "sanitizes invalid IDs with ':' and '.'" do
      context =
        %Context{
          messages: [
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [
                ToolCall.new("functions.add:0", "add", ~s({"a":1,"b":2})),
                ToolCall.new("calc.mul.1", "mul", ~s({"a":2,"b":3}))
              ]
            },
            %Message{role: :tool, tool_call_id: "functions.add:0", content: "3"},
            %Message{role: :tool, tool_call_id: "calc.mul.1", content: "6"}
          ]
        }

      updated =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize},
          tool_call_id_compat: :auto
        )

      [assistant_msg, tool_msg_1, tool_msg_2] = updated.messages
      [first_call, second_call] = assistant_msg.tool_calls

      assert first_call.id == "functions_add_0"
      assert second_call.id == "calc_mul_1"
      assert tool_msg_1.tool_call_id == "functions_add_0"
      assert tool_msg_2.tool_call_id == "calc_mul_1"
    end

    test "keeps mapping stable across assistant tool calls and tool results" do
      context =
        %Context{
          messages: [
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [ToolCall.new("functions.add:0", "add", ~s({"a":1,"b":2}))]
            },
            %Message{role: :tool, tool_call_id: "functions.add:0", content: "3"}
          ]
        }

      updated =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize},
          tool_call_id_compat: :auto
        )

      [assistant_msg, tool_msg] = updated.messages
      [tool_call] = assistant_msg.tool_calls

      assert tool_call.id == "functions_add_0"
      assert tool_msg.tool_call_id == tool_call.id
    end

    test "avoids collisions when multiple IDs sanitize to the same value" do
      context =
        %Context{
          messages: [
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [
                ToolCall.new("a:b", "first", ~s({})),
                ToolCall.new("a.b", "second", ~s({}))
              ]
            },
            %Message{role: :tool, tool_call_id: "a:b", content: "ok"},
            %Message{role: :tool, tool_call_id: "a.b", content: "ok"}
          ]
        }

      updated =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize},
          tool_call_id_compat: :auto
        )

      [assistant_msg, tool_msg_1, tool_msg_2] = updated.messages
      [first_call, second_call] = assistant_msg.tool_calls

      assert first_call.id == "a_b"
      assert second_call.id == "a_b_1"
      assert tool_msg_1.tool_call_id == "a_b"
      assert tool_msg_2.tool_call_id == "a_b_1"
    end

    test "enforces max-length while preserving uniqueness" do
      context =
        %Context{
          messages: [
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [
                ToolCall.new("abc:d", "first", ~s({})),
                ToolCall.new("abc.d", "second", ~s({}))
              ]
            },
            %Message{role: :tool, tool_call_id: "abc:d", content: "ok"},
            %Message{role: :tool, tool_call_id: "abc.d", content: "ok"}
          ]
        }

      updated =
        ToolCallIdCompat.apply_context_with_policy(
          context,
          %{mode: :sanitize, max_length: 5},
          tool_call_id_compat: :auto
        )

      [assistant_msg, tool_msg_1, tool_msg_2] = updated.messages
      [first_call, second_call] = assistant_msg.tool_calls

      assert first_call.id == "abc_d"
      assert second_call.id == "abc_1"
      assert String.length(first_call.id) <= 5
      assert String.length(second_call.id) <= 5
      assert tool_msg_1.tool_call_id == first_call.id
      assert tool_msg_2.tool_call_id == second_call.id
    end
  end

  describe "apply_context_with_policy/3 with :strict" do
    test "ignores builtin tool calls during strict ID validation and turn-boundary checks" do
      context = %Context{
        messages: [
          %Message{
            role: :assistant,
            content: [],
            tool_calls: [ToolCall.new_builtin("bad:id", "web_search_call", ~s({"query":"x"}))]
          }
        ]
      }

      updated =
        ToolCallIdCompat.apply_context_with_policy(
          context,
          %{
            mode: :strict,
            invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
            enforce_turn_boundary: true
          },
          tool_call_id_compat: :auto
        )

      assert updated == context
    end

    test "ignores builtin map tool calls during turn-boundary checks" do
      context = %Context{
        messages: [
          %Message{
            role: :assistant,
            content: [],
            tool_calls: [
              %{
                "id" => "bad:id",
                "function" => %{"name" => "web_search_call", "builtin?" => true}
              }
            ]
          }
        ]
      }

      updated =
        ToolCallIdCompat.apply_context_with_policy(
          context,
          %{mode: :passthrough, enforce_turn_boundary: true},
          tool_call_id_compat: :auto
        )

      assert updated == context
    end

    test "raises when context contains incompatible IDs" do
      context =
        %Context{
          messages: [
            %Message{
              role: :assistant,
              content: [],
              tool_calls: [ToolCall.new("bad:id", "add", ~s({"a":1,"b":2}))]
            }
          ]
        }

      assert_raise ReqLLM.Error.Invalid.Parameter,
                   ~r/tool_call_id values incompatible with provider policy/,
                   fn ->
                     ToolCallIdCompat.apply_context_with_policy(
                       context,
                       %{mode: :strict, invalid_chars_regex: ~r/[^A-Za-z0-9_-]/},
                       tool_call_id_compat: :auto
                     )
                   end
    end
  end

  test "serialized tool calls, metadata and results share a stable ID under collisions" do
    calls = [%{"id" => "a:b"}, %{id: "a.b"}, %{id: "a/b"}]
    part = %{"type" => "tool_call", "id" => "a:b", "metadata" => %{"tool_call_id" => "a:b"}}

    msg = %Message{
      role: :assistant,
      content: [part, %{type: :tool_call, id: "a.b"}],
      tool_calls: calls
    }

    context = %Context{messages: [msg, Context.tool_result("a:b", "ok")]}
    assert ToolCallIdCompat.apply_context(__MODULE__, :chat, %{}, context, %{}) == context

    assert ToolCallIdCompat.apply_context_with_policy(context, [mode: :sanitize], %{
             tool_call_id_compat: :passthrough
           }) == context

    result =
      ToolCallIdCompat.apply_context_with_policy(context, [mode: :sanitize], %{
        tool_call_id_compat: nil
      })

    assert [assistant, tool] = result.messages
    assert [%{"id" => a}, %{id: b}, %{id: c}] = assistant.tool_calls
    assert length(Enum.uniq([a, b, c])) == 3
    assert tool.tool_call_id == a
    assert [%{"id" => ^a, "metadata" => %{"tool_call_id" => ^a}}, %{id: ^b}] = assistant.content
    assert ToolCallIdCompat.apply_context_with_policy(result, mode: :strict) == result
  end

  test "dropping Gemini call IDs leaves unrelated IDs intact" do
    policy = [drop_function_call_ids: true]

    body = %{
      "contents" => [
        %{"parts" => [%{"functionCall" => %{"id" => "x", "name" => "go"}}]},
        %{"id" => "keep"}
      ]
    }

    assert ToolCallIdCompat.apply_body(__MODULE__, :chat, %{}, body, %{}) == body

    expected =
      put_in(body, ["contents", Access.at(0), "parts", Access.at(0), "functionCall"], %{
        "name" => "go"
      })

    assert ToolCallIdCompat.apply_body_with_policy(body, policy) == expected
    assert ToolCallIdCompat.apply_body_with_policy(%{"id" => "keep"}, policy) == %{"id" => "keep"}
  end
end

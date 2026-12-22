defmodule ReqLLM.ToolCallIdCompatPolicyTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.ToolCall
  alias ReqLLM.ToolCallIdCompat

  defp tool_call_context(id) do
    %Context{
      messages: [
        %Message{role: :assistant, content: [], tool_calls: [ToolCall.new(id, "add", "{}")]},
        %Message{role: :tool, tool_call_id: id, content: []}
      ]
    }
  end

  describe "policy resolution" do
    test "accepts a keyword policy with default options" do
      updated =
        ToolCallIdCompat.apply_context_with_policy(tool_call_context("a.b"), mode: :sanitize)

      assert [%ToolCall{id: "a_b"}] = hd(updated.messages).tool_calls
    end

    test "an explicit :tool_call_id_compat option overrides the policy mode" do
      context = tool_call_context("a.b")

      sanitized =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :passthrough},
          tool_call_id_compat: :sanitize
        )

      assert List.last(sanitized.messages).tool_call_id == "a_b"

      assert ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize},
               tool_call_id_compat: :passthrough
             ) == context
    end

    test "a nil :tool_call_id_compat option keeps the provider mode" do
      updated =
        ToolCallIdCompat.apply_context_with_policy(tool_call_context("a.b"), %{mode: :sanitize},
          tool_call_id_compat: nil
        )

      assert List.last(updated.messages).tool_call_id == "a_b"
    end

    test "map options are read like keyword options" do
      context = tool_call_context("a.b")

      assert ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize}, %{
               tool_call_id_compat: :drop
             }) == context
    end

    test "providers without a tool_call_id_policy/3 callback pass contexts and bodies through" do
      context = tool_call_context("a.b")
      body = %{"contents" => [%{"parts" => [%{"functionCall" => %{"id" => "x"}}]}]}
      model = ReqLLM.model!("openai:gpt-4o")

      assert ToolCallIdCompat.apply_context(ReqLLM.Providers.OpenAI, :chat, model, context, []) ==
               context

      assert ToolCallIdCompat.apply_body(ReqLLM.Providers.OpenAI, :chat, model, body, []) == body
    end
  end

  describe "sanitize mode" do
    test "sanitizes map tool calls and tool_call content parts including their metadata" do
      context = %Context{
        messages: [
          %Message{
            role: :assistant,
            content: [
              %{"type" => "tool_call", "id" => "p.1", "metadata" => %{"tool_call_id" => "p.1"}},
              %{type: :tool_call, id: "p.2", metadata: %{tool_call_id: "p.2"}},
              %{type: :tool_call, id: "p.3"}
            ],
            tool_calls: [%{id: "m.1", name: "add"}, %{"id" => "m:2", "name" => "sub"}]
          },
          %Message{role: :tool, tool_call_id: "m.1", content: [%{tool_call_id: "m:2"}]}
        ]
      }

      [assistant, tool] =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize}).messages

      assert assistant.tool_calls == [
               %{id: "m_1", name: "add"},
               %{"id" => "m_2", "name" => "sub"}
             ]

      assert assistant.content == [
               %{"type" => "tool_call", "id" => "p_1", "metadata" => %{"tool_call_id" => "p_1"}},
               %{type: :tool_call, id: "p_2", metadata: %{tool_call_id: "p_2"}},
               %{type: :tool_call, id: "p_3"}
             ]

      assert tool.tool_call_id == "m_1"
      assert tool.content == [%{tool_call_id: "m_2"}]
    end

    test "skips past suffixes that are already in use" do
      context = %Context{
        messages: [
          %Message{
            role: :assistant,
            content: [],
            tool_calls: [
              ToolCall.new("a_b", "x", "{}"),
              ToolCall.new("a_b_1", "y", "{}"),
              ToolCall.new("a:b", "z", "{}")
            ]
          }
        ]
      }

      [assistant] =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize}).messages

      assert Enum.map(assistant.tool_calls, & &1.id) == ["a_b", "a_b_1", "a_b_2"]
    end

    test "leaves empty tool_call_id values untouched" do
      context = %Context{messages: [%Message{role: :tool, tool_call_id: "", content: []}]}

      assert ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize}) == context
    end

    test "a non-positive max_length does not truncate ids" do
      long_id = String.duplicate("x", 20)

      context = %Context{
        messages: [
          %Message{
            role: :assistant,
            content: [],
            tool_calls: [
              ToolCall.new(long_id <> "_", "a", "{}"),
              ToolCall.new(long_id <> ".", "b", "{}")
            ]
          }
        ]
      }

      [assistant] =
        ToolCallIdCompat.apply_context_with_policy(context, %{mode: :sanitize, max_length: 0}).messages

      assert Enum.map(assistant.tool_calls, & &1.id) == [long_id <> "_", long_id <> "__1"]
    end
  end

  describe "strict mode" do
    test "accepts ids that satisfy the character set and max_length" do
      context = tool_call_context("call_123")

      assert ToolCallIdCompat.apply_context_with_policy(context, %{mode: :strict, max_length: 8}) ==
               context
    end

    test "rejects ids longer than max_length, including tool result ids" do
      context = %Context{
        messages: [%Message{role: :tool, tool_call_id: "call_123456", content: []}]
      }

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          ToolCallIdCompat.apply_context_with_policy(context, %{mode: :strict, max_length: 8})
        end

      assert error.parameter =~ ~s("call_123456")
    end

    test "rejects map tool calls without an id" do
      context = %Context{
        messages: [
          %Message{role: :assistant, content: [], tool_calls: [%{"id" => "ok_1"}, %{name: "x"}]}
        ]
      }

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          ToolCallIdCompat.apply_context_with_policy(context, %{mode: :strict})
        end

      assert error.parameter == "tool_call_id values incompatible with provider policy: nil"
    end

    test "checks ids nested in content part metadata" do
      context = %Context{
        messages: [
          %Message{
            role: :assistant,
            content: [
              %{type: :text},
              %{type: :tool_call, metadata: %{"tool_call_id" => "bad.id"}}
            ]
          }
        ]
      }

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          ToolCallIdCompat.apply_context_with_policy(context, %{mode: :strict})
        end

      assert error.parameter =~ ~s("bad.id")
    end
  end

  describe "turn boundary enforcement" do
    test "ignores map tool calls without an id when checking for unresolved calls" do
      context = %Context{
        messages: [%Message{role: :assistant, content: [], tool_calls: [%{name: "x"}]}]
      }

      assert ToolCallIdCompat.apply_context_with_policy(context, %{enforce_turn_boundary: true}) ==
               context
    end
  end

  describe "apply_body_with_policy/3" do
    test "returns the body unchanged when dropping function call ids is disabled" do
      body = %{"contents" => [%{"parts" => [%{"functionCall" => %{"id" => "x"}}]}]}

      assert ToolCallIdCompat.apply_body_with_policy(body, %{}) == body
    end

    test "drops only functionCall ids and keeps other parts and contents" do
      body = %{
        "contents" => [
          %{"role" => "user"},
          %{"parts" => [%{"text" => "hi"}, %{"functionCall" => %{"id" => "x", "name" => "f"}}]}
        ]
      }

      assert ToolCallIdCompat.apply_body_with_policy(body, drop_function_call_ids: true) == %{
               "contents" => [
                 %{"role" => "user"},
                 %{"parts" => [%{"text" => "hi"}, %{"functionCall" => %{"name" => "f"}}]}
               ]
             }
    end

    test "leaves bodies without a contents list unchanged" do
      body = %{"messages" => []}

      assert ToolCallIdCompat.apply_body_with_policy(body, %{drop_function_call_ids: true}) ==
               body
    end
  end
end

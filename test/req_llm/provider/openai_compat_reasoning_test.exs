defmodule ReqLLM.Provider.OpenAICompatReasoningTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Response}
  alias ReqLLM.Provider.OpenAICompatReasoning, as: Reasoning

  test "an empty history accepts the assistant reply only when insertion is enabled" do
    empty = Context.new()
    data = %Response{id: "r", model: "m", context: empty, message: Context.assistant("answer")}
    details = [%{text: "retained"}]
    result = Reasoning.attach_to_response(data, details)
    assert result.message.reasoning_details == details
    assert result.context.messages == [result.message]
    assert Reasoning.attach_to_response(data, details, insert_when_empty: false).context == empty
    assert Reasoning.attach_to_response(result, [], ignore_empty: true) == result
    missing = %{data | message: nil}
    assert Reasoning.attach_to_response(missing, details) == missing

    user = Context.new([Context.user("question")])
    assert Reasoning.attach_to_context(user, result.message, details) == user
  end

  test "the encoder preserves string keys and never attaches reasoning to an unaligned history" do
    assistant = %{Context.assistant("answer") | reasoning_details: [%{text: "note"}]}
    context = Context.new([assistant])
    body = %{"messages" => [%{"role" => "assistant"}]}

    assert Reasoning.encode_in_messages(body, context, & &1.text) == %{
             "messages" => [%{"role" => "assistant", "reasoning_details" => ["note"]}]
           }

    assert Reasoning.encode_in_messages(body, Context.new(), & &1.text) == body
    assert Reasoning.encode_in_messages(%{}, context, & &1.text) == %{}
  end
end

defmodule ReqLLM.MessagingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart

  describe "ContentPart" do
    test "inspect protocol shows compact representation" do
      assert inspect(ContentPart.text("Hello")) =~ "#ContentPart<:text \"Hello\">"

      assert inspect(ContentPart.text("Very long text that should be truncated")) =~
               "Very long text that should be ...\">"

      assert inspect(ContentPart.image(<<1, 2, 3>>, "image/png")) =~
               "#ContentPart<:image image/png (3 bytes)>"

      provider_block =
        ContentPart.provider_block(:anthropic, %{"type" => "server_tool_use", "input" => %{}})

      assert inspect(provider_block) =~
               "#ContentPart<:provider_block provider: anthropic, block_type: server_tool_use>"
    end
  end

  describe "Message" do
    test "creates messages with roles" do
      content = [ContentPart.text("Hello")]

      for role <- [:user, :assistant, :system, :tool] do
        assert %Message{role: ^role, content: ^content} = %Message{role: role, content: content}
      end
    end

    test "inspect protocol shows content types" do
      assert inspect(%Message{role: :user, content: [ContentPart.text("Hi")]}) =~
               "#Message<:user text>"

      assert inspect(%Message{
               role: :assistant,
               content: [ContentPart.text("Hi"), ContentPart.thinking("Think")]
             }) =~ "#Message<:assistant text,thinking>"

      assert inspect(%Message{role: :system, content: []}) =~ "#Message<:system >"
    end
  end
end

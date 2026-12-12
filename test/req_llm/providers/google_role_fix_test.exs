defmodule ReqLLM.Providers.GoogleRoleFixTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1]

  alias ReqLLM.Context
  alias ReqLLM.Providers.Google

  describe "role conversion for Gemini" do
    test "converts assistant role to model in encoded messages" do
      context =
        Context.new([
          Context.user("Hello"),
          Context.assistant("Hi there! How can I help you?"),
          Context.user("What's 2+2?"),
          Context.assistant("2+2 equals 4")
        ])

      body = :chat |> Google.build_body("gemini-1.5-flash", context, []) |> decoded_request_body()
      contents = body["contents"]

      assert length(contents) == 4
      assert Enum.at(contents, 0)["role"] == "user"

      assert Enum.at(contents, 1)["role"] == "model",
             "Assistant role should be converted to 'model'"

      assert Enum.at(contents, 2)["role"] == "user"

      assert Enum.at(contents, 3)["role"] == "model",
             "Assistant role should be converted to 'model'"

      refute Enum.any?(contents, fn msg -> msg["role"] == "assistant" end),
             "No 'assistant' role should remain in Gemini format"
    end

    test "handles system messages separately" do
      context =
        Context.new([
          Context.system("You are a helpful assistant"),
          Context.user("Hello"),
          Context.assistant("Hi there!")
        ])

      body = :chat |> Google.build_body("gemini-1.5-flash", context, []) |> decoded_request_body()

      assert body["systemInstruction"]["parts"] == [%{"text" => "You are a helpful assistant"}]

      contents = body["contents"]
      assert length(contents) == 2
      assert Enum.at(contents, 0)["role"] == "user"
      assert Enum.at(contents, 1)["role"] == "model"
    end

    test "handles messages with different content formats" do
      messages = [
        %{"role" => "user", "content" => "Hello"},
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "Hi!"}]},
        %{"role" => "user", "content" => "How are you?"},
        %{"role" => "assistant", "content" => "I'm doing well, thanks!"}
      ]

      body =
        :chat
        |> Google.build_body("gemini-1.5-flash", nil, messages: messages)
        |> decoded_request_body()

      contents = body["contents"]

      assert Enum.at(contents, 1)["role"] == "model"
      assert Enum.at(contents, 3)["role"] == "model"
      assert Enum.at(contents, 1)["parts"] == [%{"text" => "Hi!"}]
      assert Enum.at(contents, 3)["parts"] == [%{"text" => "I'm doing well, thanks!"}]
    end
  end
end

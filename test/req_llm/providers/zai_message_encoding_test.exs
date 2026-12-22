defmodule ReqLLM.Providers.ZaiMessageEncodingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Providers.Zai

  defp encode(opts) do
    %Req.Request{options: Map.put_new(opts, :model, "glm-4.5")}
    |> Zai.encode_body()
    |> ReqLLM.Test.Helpers.json_body()
  end

  defp encode_messages(messages), do: encode(%{context: %Context{messages: messages}})["messages"]

  defp weather_tool do
    ReqLLM.Tool.new!(
      name: "get_weather",
      description: "Weather lookup",
      parameter_schema: [city: [type: :string, required: true]],
      callback: fn _ -> {:ok, "sunny"} end
    )
  end

  defp decode(message, opts) do
    choice = %{"message" => Map.put(message, "role", "assistant"), "finish_reason" => "stop"}

    body = %{
      "id" => "resp-1",
      "model" => "glm-4.5",
      "choices" => [choice],
      "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 3, "total_tokens" => 5}
    }

    request = %Req.Request{options: Map.merge(%{model: "glm-4.5", json_repair: false}, opts)}

    {_request, %{body: reply}} =
      Zai.decode_response({request, %Req.Response{status: 200, body: body}})

    reply
  end

  describe "message content encoding" do
    test "string message content is sent as plain text" do
      assert [%{"role" => "user", "content" => "plain question"}] =
               encode_messages([%Message{role: :user, content: "plain question"}])
    end

    test "atom- and string-keyed image_url maps become image_url parts" do
      [message] =
        encode_messages([
          %Message{
            role: :user,
            content: [
              %{type: :text, text: "Compare"},
              %{type: :image_url, url: "https://example.com/a.png"},
              %{"type" => "image_url", "url" => "https://example.com/b.png"}
            ]
          }
        ])

      assert message["content"] == [
               %{"type" => "text", "text" => "Compare"},
               %{"type" => "image_url", "image_url" => %{"url" => "https://example.com/a.png"}},
               %{"type" => "image_url", "image_url" => %{"url" => "https://example.com/b.png"}}
             ]
    end

    test "untyped, unknown and thinking parts are dropped" do
      [message] =
        encode_messages([
          %Message{
            role: :assistant,
            content: [
              %{type: :thinking, text: "private"},
              %{"text" => "no type"},
              %{"type" => "audio_url", "url" => "https://example.com/a.mp3"},
              %{"type" => "image", "data" => "AQI="},
              %{type: :text, text: "Visible"}
            ]
          }
        ])

      assert message["content"] == "Visible"
    end

    test "an empty tool_calls list adds no tool_calls field" do
      [message] = encode_messages([%Message{role: :assistant, content: [], tool_calls: []}])

      refute Map.has_key?(message, "tool_calls")
      assert message["content"] == []
    end
  end

  describe "request options" do
    test "tools carry an explicit tool_choice and top-level response_format" do
      format = %{type: "json_object"}

      body =
        encode(%{
          context: Context.new([Context.user("Weather?")]),
          tools: [weather_tool()],
          tool_choice: "required",
          response_format: format
        })

      assert [%{"type" => "function", "function" => %{"name" => "get_weather"}}] = body["tools"]
      assert body["tool_choice"] == "required"
      assert body["response_format"] == %{"type" => "json_object"}
    end

    test "requests without a context fall back to raw messages" do
      messages = [%{role: "user", content: "raw"}]

      assert encode(%{messages: messages})["messages"] == [
               %{"role" => "user", "content" => "raw"}
             ]

      assert encode(%{})["messages"] == []
    end
  end

  describe "response decoding" do
    test "non-200 responses use the default API error" do
      body = %{"error" => %{"message" => "insufficient balance"}}
      request = %Req.Request{options: %{model: "glm-4.5"}}

      {_request, error} = Zai.decode_response({request, %Req.Response{status: 402, body: body}})

      assert %ReqLLM.Error.API.Response{status: 402, response_body: ^body} = error
    end

    test "a reply without a request context keeps only the response" do
      reply = decode(%{"content" => "Hi"}, %{})

      assert ReqLLM.Response.text(reply) == "Hi"
      assert reply.usage.total_tokens == 5
    end

    test "json_schema object output without text content yields no object" do
      reply =
        decode(
          %{"content" => nil, "reasoning_content" => "I will not answer in JSON"},
          %{operation: :object, provider_options: [response_format: %{type: "json_schema"}]}
        )

      assert reply.object == nil
      assert reply.usage.reasoning_tokens == 3
    end

    test "tool-mode object output without tool calls yields no object" do
      reply = decode(%{"content" => ~s({"looks":"like json"})}, %{operation: :object})

      assert reply.object == nil
    end

    test "usage without choices is passed through unchanged" do
      usage = %{"prompt_tokens" => 4, "completion_tokens" => 1}

      assert Zai.extract_usage(%{"usage" => usage}, nil) == {:ok, usage}
    end
  end
end

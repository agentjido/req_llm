defmodule ReqLLM.Providers.AmazonBedrock.OpenAIInvokeTest do
  @moduledoc """
  Tests GPT OSS requests, responses and stream events on the Bedrock
  InvokeModel route, and Anthropic beta headers on the Mantle Messages API.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Providers.AmazonBedrock, StreamChunk}

  @creds [access_key_id: "AKIATEST", secret_access_key: "secretTEST", region: "us-east-1"]

  setup do
    %{model: ReqLLM.model!("amazon-bedrock:openai.gpt-oss-120b")}
  end

  test "drops the tool name from tool result messages", %{model: model} do
    context =
      Context.new([
        Context.user("Weather?"),
        Context.assistant("", tool_calls: [{"get_weather", %{"city" => "Oslo"}, id: "call_1"}]),
        Context.tool_result("call_1", "get_weather", "Sunny")
      ])

    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, @creds)

    assert [_user, _assistant, tool_message] = Jason.decode!(request.body)["messages"]
    assert tool_message["role"] == "tool"
    assert tool_message["tool_call_id"] == "call_1"
    refute Map.has_key?(tool_message, "name")
  end

  test "maps a length finish reason", %{model: model} do
    {:ok, request} =
      AmazonBedrock.prepare_request(:chat, model, Context.new([Context.user("Hi")]), @creds)

    body = %{
      "id" => "chatcmpl-1",
      "choices" => [
        %{
          "message" => %{"role" => "assistant", "content" => "Partial"},
          "finish_reason" => "length"
        }
      ]
    }

    {_request, response} =
      AmazonBedrock.decode_response({request, %Req.Response{status: 200, body: body}})

    assert response.body.finish_reason == :length
    assert ReqLLM.Response.text(response.body) == "Partial"
  end

  describe "stream events" do
    test "turns invocation metrics into usage", %{model: model} do
      event = %{
        "amazon-bedrock-invocationMetrics" => %{"inputTokenCount" => 5, "outputTokenCount" => 7}
      }

      assert [%StreamChunk{type: :meta, metadata: %{usage: usage}}] =
               AmazonBedrock.decode_stream_event(event, model)

      assert usage == %{input_tokens: 5, output_tokens: 7, cached_tokens: 0, reasoning_tokens: 0}
    end

    test "emits nothing for a chunk without choices or a payload that cannot be unwrapped", %{
      model: model
    } do
      assert AmazonBedrock.decode_stream_event(
               %{"object" => "chat.completion.chunk", "choices" => []},
               model
             ) == []

      assert AmazonBedrock.decode_stream_event(%{"bytes" => "not base64!"}, model) == []
    end
  end

  test "sends Anthropic beta flags to the Mantle Messages API" do
    model = ReqLLM.model!("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

    opts =
      Keyword.put(@creds, :provider_options,
        endpoint: :mantle,
        anthropic_beta: ["context-1m-2025-08-07", "token-efficient-tools-2025-02-19"]
      )

    {:ok, request} =
      AmazonBedrock.prepare_request(:chat, model, Context.new([Context.user("Hi")]), opts)

    assert Req.Request.get_header(request, "anthropic-version") == ["2023-06-01"]

    assert Req.Request.get_header(request, "anthropic-beta") == [
             "context-1m-2025-08-07,token-efficient-tools-2025-02-19"
           ]
  end
end

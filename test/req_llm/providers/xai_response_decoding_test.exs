defmodule ReqLLM.Providers.XAIResponseDecodingTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.XAI, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.XAI

  defp request(options) do
    model = ReqLLM.model!("xai:grok-4.3")

    base = %{
      context: Context.new([Context.user("Extract the person")]),
      model: model.id,
      operation: :chat,
      stream: false
    }

    %{Req.new() | options: Map.merge(base, Map.new(options))}
    |> Req.Request.put_private(:req_llm_model, model)
  end

  defp chat_body(message) do
    %{
      "id" => "chat_1",
      "model" => "grok-4.3",
      "choices" => [%{"index" => 0, "finish_reason" => "stop", "message" => message}],
      "usage" => %{"prompt_tokens" => 4, "completion_tokens" => 6, "total_tokens" => 10}
    }
  end

  defp responses_body(usage) do
    %{
      "id" => "resp_1",
      "model" => "grok-4.3",
      "status" => "completed",
      "output" => [
        %{
          "id" => "msg_1",
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => [%{"type" => "output_text", "text" => "Found it", "annotations" => []}]
        }
      ]
    }
    |> then(fn body -> if usage, do: Map.put(body, "usage", usage), else: body end)
  end

  describe "chat completions decoding" do
    test "non-200 responses become xAI API errors carrying the body" do
      body = %{"error" => %{"message" => "Incorrect API key"}}

      {_req, error} =
        XAI.decode_response({request([]), %Req.Response{status: 401, body: body}})

      assert %ReqLLM.Error.API.Response{
               reason: "xAI API error",
               status: 401,
               response_body: ^body
             } =
               error
    end

    test "a non-object body is reported as a decode error" do
      {_req, error} =
        XAI.decode_response(
          {request([]), %Req.Response{status: 200, body: ~s(["not", "an", "object"])}}
        )

      assert %ReqLLM.Error.API.Response{reason: "xAI response decode error: invalid body"} = error
      assert error.response_body == ["not", "an", "object"]
    end

    test "streaming requests return the real-time stream without decoding a body" do
      stream = [ReqLLM.StreamChunk.text("Hel"), ReqLLM.StreamChunk.text("lo")]
      req = request(stream: true) |> Req.Request.put_private(:real_time_stream, stream)

      {_req, resp} = XAI.decode_response({req, %Req.Response{status: 200, body: ""}})

      assert %ReqLLM.Response{stream?: true, stream: ^stream, model: "grok-4.3", message: nil} =
               resp.body

      assert resp.body.context == req.options.context
      assert resp.body.usage.total_tokens == 0
    end
  end

  describe "object decoding" do
    test "reads the object from the structured_output tool call" do
      body =
        chat_body(%{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{
              "id" => "call_1",
              "type" => "function",
              "function" => %{
                "name" => "structured_output",
                "arguments" => ~s({"name":"Ada","age":36})
              }
            }
          ]
        })

      {_req, resp} =
        XAI.decode_response({request(operation: :object), %Req.Response{status: 200, body: body}})

      assert resp.body.object == %{"name" => "Ada", "age" => 36}
    end

    test "parses JSON text content when no tool was called" do
      body = chat_body(%{"role" => "assistant", "content" => ~s({"name":"Grace","age":45})})

      {_req, resp} =
        XAI.decode_response({request(operation: :object), %Req.Response{status: 200, body: body}})

      assert resp.body.object == %{"name" => "Grace", "age" => 45}
      assert List.last(resp.body.context.messages).role == :assistant
    end

    test "leaves the object nil when text content is not a JSON object" do
      for content <- ["I could not find a person.", "[1, 2, 3]"] do
        body = chat_body(%{"role" => "assistant", "content" => content})

        {_req, resp} =
          XAI.decode_response(
            {request(operation: :object), %Req.Response{status: 200, body: body}}
          )

        assert resp.body.object == nil, "expected nil object for #{inspect(content)}"
      end
    end
  end

  describe "Responses API decoding" do
    test "maps num_sources_used to web search source usage" do
      body = responses_body(%{"input_tokens" => 5, "output_tokens" => 2, "num_sources_used" => 3})

      {_req, resp} =
        XAI.decode_response(
          {request(xai_api_type: :responses), %Req.Response{status: 200, body: body}}
        )

      assert ReqLLM.Response.text(resp.body) == "Found it"
      assert resp.body.usage.tool_usage == %{web_search: %{count: 3, unit: :source}}
    end

    test "keeps decoded usage untouched when no server-side tools ran" do
      body = responses_body(%{"input_tokens" => 5, "output_tokens" => 2})

      {_req, resp} =
        XAI.decode_response(
          {request(xai_api_type: :responses), %Req.Response{status: 200, body: body}}
        )

      assert Map.get(resp.body.usage, :tool_usage, %{}) == %{}
      assert resp.body.usage.input_tokens == 5
    end

    test "decodes bodies without usage" do
      {_req, resp} =
        XAI.decode_response(
          {request(xai_api_type: :responses),
           %Req.Response{status: 200, body: responses_body(nil)}}
        )

      assert ReqLLM.Response.text(resp.body) == "Found it"
    end

    test "returns Responses API errors as-is" do
      body = %{"error" => %{"message" => "model not found"}}

      {_req, error} =
        XAI.decode_response(
          {request(xai_api_type: :responses), %Req.Response{status: 404, body: body}}
        )

      assert %ReqLLM.Error.API.Response{status: 404} = error
    end
  end

  describe "extract_usage/2 server-side tool counts" do
    test "prefers web_search_calls from usage details over source counts" do
      usage = %{
        "prompt_tokens" => 1,
        "num_sources_used" => 9,
        "server_side_tool_usage_details" => %{"web_search_calls" => 2}
      }

      assert {:ok, %{tool_usage: %{web_search: %{count: 2, unit: :call}}}} =
               XAI.extract_usage(%{"usage" => usage}, nil)
    end

    test "falls back to server_side_tool_usage counters on the body" do
      for {key, counter} <- [
            {"server_side_tool_usage", %{"web_search" => 4}},
            {"server_side_tool_usage", %{"SERVER_SIDE_TOOL_WEB_SEARCH" => 4}},
            {"server_side_tool_use", %{"x_search" => 4}},
            {"server_side_tool_use", %{"SERVER_SIDE_TOOL_X_SEARCH" => 4}}
          ] do
        body = %{"usage" => %{"prompt_tokens" => 1}, key => counter}

        assert {:ok, usage} = XAI.extract_usage(body, nil)
        assert usage.tool_usage == %{web_search: %{count: 4, unit: :source}}
        assert usage["cached_tokens"] == 0
      end
    end

    test "adds no tool usage when counters are zero or missing" do
      assert {:ok, usage} =
               XAI.extract_usage(
                 %{
                   "usage" => %{"prompt_tokens" => 1},
                   "server_side_tool_usage" => %{"web_search" => 0}
                 },
                 nil
               )

      refute Map.has_key?(usage, :tool_usage)
      assert {:error, :no_usage_found} = XAI.extract_usage(%{"id" => "x"}, nil)
    end
  end

  describe "decode_stream_event/2" do
    test "routes Responses API events to the Responses decoder" do
      model = ReqLLM.model!("xai:grok-4.3")

      for event <- [
            %{event: "response.output_text.delta", data: %{"delta" => "Hi"}},
            %{data: %{"type" => "response.output_text.delta", "delta" => "Hi"}},
            %{
              data: %{
                "event" => "response.output_text.delta",
                "type" => "response.output_text.delta",
                "delta" => "Hi"
              }
            }
          ] do
        assert [%ReqLLM.StreamChunk{type: :content, text: "Hi"}] =
                 XAI.decode_stream_event(event, model)
      end
    end

    test "decodes chat completion deltas with the default decoder" do
      model = ReqLLM.model!("xai:grok-4.3")
      event = %{data: %{"choices" => [%{"index" => 0, "delta" => %{"content" => "Yo"}}]}}

      assert [%ReqLLM.StreamChunk{type: :content, text: "Yo"}] =
               XAI.decode_stream_event(event, model)
    end
  end
end

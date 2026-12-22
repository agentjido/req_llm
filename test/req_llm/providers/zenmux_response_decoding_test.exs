defmodule ReqLLM.Providers.ZenmuxResponseDecodingTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Zenmux, async: true

  alias ReqLLM.Providers.Zenmux

  defp model, do: ReqLLM.model!("zenmux:xiaomi/mimo-v2-flash")

  defp request do
    %Req.Request{
      options: [context: context_fixture(), stream: false],
      private: %{req_llm_model: model()}
    }
  end

  defp chat_body(message) do
    %{
      "choices" => [
        %{"message" => Map.put(message, "role", "assistant"), "finish_reason" => "stop"}
      ],
      "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
    }
  end

  test "non-200 responses use the default API error" do
    body = %{"error" => %{"message" => "model unavailable"}}

    {_req, error} = Zenmux.decode_response({request(), %Req.Response{status: 503, body: body}})

    assert %ReqLLM.Error.API.Response{status: 503, response_body: ^body} = error
  end

  test "reasoning without tool markers stays reasoning and adds no tool calls" do
    body = chat_body(%{"content" => "Paris", "reasoning" => "The capital of France is Paris."})

    {_req, resp} = Zenmux.decode_response({request(), %Req.Response{status: 200, body: body}})

    assert ReqLLM.Response.tool_calls(resp.body) == []
    assert ReqLLM.Response.text(resp.body) == "Paris"
    assert ReqLLM.Response.thinking(resp.body) == "The capital of France is Paris."
  end

  test "JSON string bodies are decoded like maps" do
    body = chat_body(%{"content" => "From a string body"})

    {_req, resp} =
      Zenmux.decode_response({request(), %Req.Response{status: 200, body: Jason.encode!(body)}})

    assert ReqLLM.Response.text(resp.body) == "From a string body"
    assert resp.body.usage.input_tokens == 3
  end

  test "translate_options passes unknown reasoning_effort values through" do
    {opts, _warnings} = Zenmux.translate_options(:chat, model(), reasoning_effort: "max")

    assert opts[:reasoning_effort] == "max"
  end

  test "prepare_request(:object) puts structured_output ahead of caller tools" do
    {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

    lookup =
      ReqLLM.Tool.new!(
        name: "lookup",
        description: "Lookup",
        parameter_schema: [q: [type: :string]],
        callback: fn _ -> {:ok, "ok"} end
      )

    {:ok, request} =
      Zenmux.prepare_request(:object, model(), context_fixture(),
        compiled_schema: schema,
        tools: [lookup]
      )

    assert Enum.map(request.options[:tools], & &1.name) == ["structured_output", "lookup"]
  end
end

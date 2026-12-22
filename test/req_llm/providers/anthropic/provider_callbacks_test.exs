defmodule ReqLLM.Providers.Anthropic.ProviderCallbacksTest do
  @moduledoc """
  Tests Anthropic provider callbacks for error decoding, streaming response
  shells, structured output extraction, tool choice and output config.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Anthropic, async: true

  import ReqLLM.Test.AnthropicToolHelpers, only: [deferred_tool: 1, encode_tools: 3]

  alias ReqLLM.Providers.Anthropic

  @model_spec "anthropic:claude-sonnet-4-5-20250929"

  describe "decode_response/1 errors" do
    test "uses the API error message, then the error type, as the reason" do
      request = chat_request()

      for {body, reason} <- [
            {%{"error" => %{"type" => "invalid_request_error", "message" => "max_tokens: bad"}},
             "max_tokens: bad"},
            {%{"error" => %{"type" => "permission_error"}}, "permission_error"},
            {%{"type" => "error"}, "Anthropic API error"}
          ] do
        raw = Jason.encode!(body)

        {_request, error} =
          Anthropic.decode_response({request, %Req.Response{status: 403, body: raw}})

        assert %ReqLLM.Error.API.Response{status: 403, reason: ^reason, response_body: ^raw} =
                 error
      end
    end
  end

  describe "decode_response/1 streaming" do
    test "wraps the real-time stream in a streaming response" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hi")])
      stream = Stream.map([1], & &1)

      request =
        chat_request(context: context, stream: true)
        |> Req.Request.put_private(:real_time_stream, stream)

      {_request, response} =
        Anthropic.decode_response({request, %Req.Response{status: 200, body: ""}})

      assert %ReqLLM.Response{stream?: true, message: nil, context: ^context} = response.body
      assert response.body.stream == stream
      assert response.body.model == "claude-sonnet-4-5-20250929"
      assert "stream-" <> _ = response.body.id
    end

    test "keeps a stream already present in the body" do
      stream = Stream.map([1, 2], & &1)

      {_request, response} =
        Anthropic.decode_response(
          {chat_request(stream: true), %Req.Response{status: 200, body: stream}}
        )

      assert response.body.stream == stream
      assert response.body.stream? == true
    end
  end

  describe "decode_response/1 model resolution" do
    test "uses the stored model when the request has no model option" do
      model = ReqLLM.model!(@model_spec)

      request =
        Req.new()
        |> Req.Request.put_private(:req_llm_model, model)

      body = %{
        "id" => "msg_1",
        "content" => [%{"type" => "text", "text" => "Hi"}],
        "stop_reason" => "end_turn"
      }

      {_request, response} =
        Anthropic.decode_response({request, %Req.Response{status: 200, body: body}})

      assert response.body.model == model.id
      assert ReqLLM.Response.text(response.body) == "Hi"
    end
  end

  describe "decode_response/1 objects" do
    test "falls back to the structured_output tool call when the JSON text does not parse" do
      request =
        chat_request(
          operation: :object,
          provider_options: [output_format: %{type: "json_schema", schema: %{}}]
        )

      body = %{
        "id" => "msg_obj",
        "content" => [
          %{"type" => "text", "text" => "Here you go:"},
          %{
            "type" => "tool_use",
            "id" => "toolu_1",
            "name" => "structured_output",
            "input" => %{"name" => "Ada"}
          }
        ],
        "stop_reason" => "tool_use"
      }

      {_request, response} =
        Anthropic.decode_response({request, %Req.Response{status: 200, body: body}})

      assert response.body.object == %{"name" => "Ada"}
    end

    test "parses the JSON text in json_schema mode" do
      request =
        chat_request(
          operation: :object,
          provider_options: [output_format: %{type: "json_schema", schema: %{}}]
        )

      body = %{
        "id" => "msg_obj",
        "content" => [%{"type" => "text", "text" => ~s({"name":"Grace"})}],
        "stop_reason" => "end_turn"
      }

      {_request, response} =
        Anthropic.decode_response({request, %Req.Response{status: 200, body: body}})

      assert response.body.object == %{"name" => "Grace"}
    end
  end

  describe "request body" do
    test "normalizes string tool choices" do
      tool =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Look something up",
          parameter_schema: [q: [type: :string]],
          callback: fn _ -> {:ok, "ok"} end
        )

      for {choice, expected} <- [
            {"auto", %{"type" => "auto"}},
            {"required", %{"type" => "any"}},
            {"none", %{"type" => "none"}}
          ] do
        body = encoded_body(tools: [tool], tool_choice: choice)
        assert body["tool_choice"] == expected
      end
    end
  end

  describe "prompt caching" do
    test "keeps a cache_control the last tool already declares" do
      own = %{"type" => "ephemeral", "ttl" => "1h"}

      tool =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Look something up",
          parameter_schema: [q: [type: :string]],
          callback: fn _ -> {:ok, "ok"} end,
          provider_options: [anthropic: [cache_control: own]]
        )

      body = encoded_body(tools: [tool], anthropic_prompt_cache: true)

      assert [%{"cache_control" => ^own}] = body["tools"]
    end

    test "keeps a cache_control the last system block already declares" do
      own = %{type: "ephemeral", ttl: "1h"}

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system([
            ReqLLM.Message.ContentPart.text("Rules."),
            ReqLLM.Message.ContentPart.text("Reference.", %{cache_control: own})
          ]),
          ReqLLM.Context.user("Hello")
        ])

      body = chat_request(context: context, anthropic_prompt_cache: true) |> encoded()

      assert body["system"] == [
               %{"type" => "text", "text" => "Rules."},
               %{
                 "type" => "text",
                 "text" => "Reference.",
                 "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
               }
             ]
    end

    test "puts no cache breakpoint on a deferred tool" do
      [encoded] = encode_tools([deferred_tool("deferred")], [], anthropic_prompt_cache: true)

      assert encoded["defer_loading"] == true
      refute Map.has_key?(encoded, "cache_control")
    end
  end

  describe "map_reasoning_effort_to_budget/1" do
    test "returns no budget for :none and the medium budget for :default" do
      assert Anthropic.map_reasoning_effort_to_budget(:none) == nil
      assert Anthropic.map_reasoning_effort_to_budget("none") == nil
      assert Anthropic.map_reasoning_effort_to_budget(:default) == 2_048
    end
  end

  defp chat_request(extra \\ []) do
    model = ReqLLM.model!(@model_spec)

    {context, extra} =
      Keyword.pop(extra, :context, ReqLLM.Context.new([ReqLLM.Context.user("Hello")]))

    {operation, extra} = Keyword.pop(extra, :operation, :chat)

    {:ok, request} =
      Anthropic.prepare_request(:chat, model, context, [api_key: "test-key"] ++ extra)

    Req.Request.merge_options(request, operation: operation)
  end

  defp encoded(request), do: request |> Anthropic.encode_body() |> ReqLLM.Test.Helpers.json_body()

  defp encoded_body(opts) do
    model = ReqLLM.model!(@model_spec)
    context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

    {:ok, request} =
      Anthropic.prepare_request(:chat, model, context, [api_key: "test-key"] ++ opts)

    request |> Anthropic.encode_body() |> ReqLLM.Test.Helpers.json_body()
  end
end

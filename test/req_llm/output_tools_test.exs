defmodule ReqLLM.OutputToolsTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.Context
  alias ReqLLM.Output
  alias ReqLLM.Response
  alias ReqLLM.StreamResponse
  alias ReqLLM.Tool
  alias ReqLLM.ToolCall

  @model "anthropic:claude-opus-4-8"

  defmodule Endpoint do
    def init(owner), do: owner

    def call(conn, owner) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(owner, {:request, request, Plug.Conn.get_req_header(conn, "anthropic-beta")})

      case conn.request_path do
        "/responses" ->
          openai_response(conn, request)

        "/chat/completions" ->
          choice = %{index: 0, delta: %{content: ~s({"count":3})}, finish_reason: "stop"}
          data = "data: #{Jason.encode!(%{choices: [choice]})}\n\ndata: [DONE]\n\n"
          send_stream(conn, data)

        _ ->
          anthropic_response(conn, request)
      end
    end

    defp openai_response(conn, request) do
      events =
        if Enum.any?(request["input"], &(&1["type"] == "function_call_output")) do
          search = %{type: "web_search_call", id: "ws_1", status: "completed"}

          [
            %{type: "response.output_item.done", output_index: 0, item: search},
            %{type: "response.output_text.delta", output_index: 1, delta: ~s({"count":3})}
          ]
        else
          call = %{type: "function_call", call_id: "call_1", name: "count", arguments: "{}"}
          [%{type: "response.output_item.done", output_index: 0, item: call}]
        end

      done = %{type: "response.completed", response: %{id: "resp_1", status: "completed"}}
      send_events(conn, events ++ [done])
    end

    defp anthropic_response(conn, request) do
      {block, delta, reason} =
        if length(request["messages"]) == 1 do
          reason = if request["max_tokens"] == 1, do: "max_tokens", else: "tool_use"
          name = request["tool_choice"]["name"] || "count"

          {%{type: "tool_use", id: "toolu_1", name: name, input: %{}},
           %{type: "input_json_delta", partial_json: "{}"}, reason}
        else
          {%{type: "text", text: ""}, %{type: "text_delta", text: ~s({"count":3})}, "end_turn"}
        end

      message = %{
        type: "message",
        id: "msg_1",
        role: "assistant",
        model: request["model"],
        content: [],
        usage: %{input_tokens: 5, output_tokens: 1}
      }

      if request["stream"] do
        events = [
          %{type: "message_start", message: message},
          %{type: "content_block_start", index: 0, content_block: block},
          %{type: "content_block_delta", index: 0, delta: delta},
          %{type: "content_block_stop", index: 0},
          %{type: "message_delta", delta: %{stop_reason: reason}, usage: %{output_tokens: 5}},
          %{type: "message_stop"}
        ]

        send_events(conn, events)
      else
        content = if delta[:text], do: %{block | text: delta.text}, else: block
        response = Map.merge(message, %{content: [content], stop_reason: reason})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(response))
      end
    end

    defp send_events(conn, events) do
      data = Enum.map_join(events, &"event: #{&1.type}\ndata: #{Jason.encode!(&1)}\n\n")
      send_stream(conn, data)
    end

    defp send_stream(conn, data) do
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, data)
    end
  end

  setup do
    server = start_supervised!({Bandit, plug: {Endpoint, self()}, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    tool =
      Tool.new!(
        name: "count",
        description: "Count items",
        parameter_schema: [],
        callback: fn _ -> {:ok, 3} end
      )

    output = Output.object(count: [type: :pos_integer, required: true])

    opts = [
      api_key: "test-key",
      base_url: "http://127.0.0.1:#{port}",
      max_retries: 0,
      output: output,
      tools: [tool],
      tool_choice: :auto,
      reasoning_effort: :low,
      provider_options: [anthropic_prompt_cache: true]
    ]

    {:ok, opts: opts}
  end

  for mode <- [:buffered, :stream] do
    @tag mode: mode
    test "Anthropic keeps the schema and tools through a #{mode} tool loop", %{
      mode: mode,
      opts: opts
    } do
      opts = Keyword.put(opts, :output_validation, :strict)
      assert {:ok, first} = turn(mode, "Count items", opts)
      assert_receive {:request, body, betas}
      assert [%{"name" => "count", "cache_control" => %{"type" => "ephemeral"}}] = body["tools"]
      assert body["tool_choice"] == %{"type" => "auto"}
      assert body["output_config"]["effort"] == "low"
      assert %{"type" => "json_schema", "schema" => schema} = body["output_config"]["format"]
      assert schema["required"] == ["count"]
      assert schema["additionalProperties"] == false
      refute Map.has_key?(schema["properties"]["count"], "minimum")
      refute Map.has_key?(body, "output_format")
      refute Enum.any?(betas, &String.contains?(&1, "structured-outputs-"))

      assert [call] = Response.tool_calls(first)
      assert ToolCall.name(call) == "count"
      assert is_nil(first.object)
      refute Map.has_key?(first.provider_meta, :req_llm_output)
      context = Context.execute_and_append_tools(first.context, [call], opts[:tools])

      assert {:ok, final} = turn(mode, context, opts)
      assert_receive {:request, next, _}
      assert next["output_config"] == body["output_config"]
      assert next["tools"] == body["tools"]
      assert next["tool_choice"] == body["tool_choice"]

      assert %{
               "content" => [
                 %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "3"}
               ]
             } = List.last(next["messages"])

      assert Response.tool_calls(final) == []
      assert final.provider_meta.req_llm_output.valid?
      assert Response.output(final, opts[:output]) == %{"count" => 3}
      assert Response.text(final) == ~s({"count":3})
      refute_received {:request, _, _}
    end

    @tag mode: mode
    test "direct #{mode} object generation still forces the output tool", %{
      mode: mode,
      opts: opts
    } do
      {output, opts} = Keyword.pop!(opts, :output)
      opts = Keyword.put(opts, :output_validation, :strict)

      result =
        case mode do
          :buffered ->
            ReqLLM.generate_object(@model, "Count items", output.schema, opts)

          :stream ->
            {:ok, stream} = ReqLLM.stream_object(@model, "Count items", output.schema, opts)
            StreamResponse.to_response(stream)
        end

      assert_receive {:request, body, _}
      assert body["tool_choice"] == %{"type" => "tool", "name" => "structured_output"}
      refute get_in(body, ["output_config", "format"])

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :structured_output_validation_failed}} =
               result
    end

    @tag mode: mode
    test "strict validation rejects a truncated #{mode} tool turn", %{mode: mode, opts: opts} do
      opts = Keyword.merge(opts, max_tokens: 1, output_validation: :strict)

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :structured_output_validation_failed}} =
               turn(mode, "Count items", opts)
    end
  end

  test "Anthropic accepts flat provider option maps alongside the schema", %{opts: opts} do
    opts = Keyword.put(opts, :provider_options, %{"anthropic_prompt_cache" => true})
    assert {:ok, _} = turn(:buffered, "Count items", opts)
    assert_receive {:request, body, _}
    assert body["output_config"]["format"]["type"] == "json_schema"
    assert [%{"name" => "count", "cache_control" => %{"type" => "ephemeral"}}] = body["tools"]
  end

  test "an explicit Anthropic strict tool takes precedence over native output", %{opts: opts} do
    opts = Keyword.put(opts, :provider_options, anthropic_structured_output_mode: :tool_strict)
    opts = Keyword.put(opts, :output_validation, :strict)

    assert {:error, %ReqLLM.Error.Validation.Error{tag: :structured_output_validation_failed}} =
             turn(:buffered, "Count items", opts)

    assert_receive {:request, body, _}
    assert body["tool_choice"] == %{"type" => "tool", "name" => "structured_output"}
    refute get_in(body, ["output_config", "format"])
  end

  test "repair skips tool calls and strict validation rejects an invalid final answer", %{
    opts: opts
  } do
    owner = self()

    repair = fn result ->
      send(owner, {:repair, result.value})
      {:error, :invalid}
    end

    output = Output.object(name: [type: :string, required: true])
    opts = Keyword.merge(opts, output: output, output_validation: :strict, output_repair: repair)

    for mode <- [:buffered, :stream] do
      assert {:ok, response} = turn(mode, "Count items", opts)
      assert [call] = Response.tool_calls(response)
      assert call.id == "toolu_1"
      refute_received {:repair, _}

      context = Context.append(response.context, Context.tool_result(call.id, "count", "3"))

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :structured_output_validation_failed}} =
               turn(mode, context, opts)

      assert_received {:repair, %{"count" => 3}}
      refute_received {:repair, _}
    end
  end

  test "OpenAI Responses defers validation for local calls and reads final JSON after web search",
       %{opts: opts} do
    model = "openai:gpt-4o-2024-08-06"
    tools = opts[:tools] ++ [%{"type" => "web_search"}]

    opts =
      opts
      |> Keyword.drop([:provider_options, :reasoning_effort])
      |> Keyword.merge(tools: tools, output_validation: :strict)

    assert {:ok, stream} = ReqLLM.stream_text(model, "Count items", opts)
    assert {:ok, first} = StreamResponse.to_response(stream)
    assert_receive {:request, body, _}
    assert [%{"name" => "count"}, %{"type" => "web_search"}] = body["tools"]
    assert body["text"]["format"]["type"] == "json_schema"
    assert [call] = Response.tool_calls(first)
    assert call.id == "call_1"
    refute Map.has_key?(first.provider_meta, :req_llm_output)

    context = Context.execute_and_append_tools(first.context, [call], tools)
    assert {:ok, stream} = ReqLLM.stream_text(model, context, opts)
    assert {:ok, final} = StreamResponse.to_response(stream)
    assert_receive {:request, next, _}
    assert next["tools"] == body["tools"]
    assert next["text"]["format"] == body["text"]["format"]

    assert %{"type" => "function_call_output", "call_id" => "call_1", "output" => "3"} =
             List.last(next["input"])

    assert [search] = Response.tool_calls(final)
    assert ToolCall.builtin?(search)
    assert final.provider_meta.req_llm_output.valid?
    assert Response.output(final, opts[:output]) == %{"count" => 3}
  end

  test "OpenAI Chat Completions streams with the caller's tool and response format", %{opts: opts} do
    model = %{
      id: "local-chat",
      provider: :openai,
      extra: %{wire: %{protocol: "openai_chat"}},
      capabilities: %{chat: true, json: %{schema: true}, tools: %{enabled: true}}
    }

    opts =
      opts
      |> Keyword.delete(:reasoning_effort)
      |> Keyword.put(:provider_options, %{openai_json_schema_strict: false})

    assert {:ok, stream} = ReqLLM.stream_text(model, "Count items", opts)
    assert {:ok, response} = StreamResponse.to_response(stream)
    assert_receive {:request, body, _}
    assert [%{"function" => %{"name" => "count"}}] = body["tools"]
    assert body["tool_choice"] == "auto"
    assert body["response_format"]["type"] == "json_schema"
    assert body["response_format"]["json_schema"]["strict"] == false
    assert body["response_format"]["json_schema"]["schema"]["required"] == ["count"]
    assert Response.output(response, opts[:output]) == %{"count" => 3}
  end

  defp turn(:buffered, prompt, opts), do: ReqLLM.generate_text(@model, prompt, opts)

  defp turn(:stream, prompt, opts) do
    with {:ok, stream} <- ReqLLM.stream_text(@model, prompt, opts) do
      StreamResponse.to_response(stream)
    end
  end
end

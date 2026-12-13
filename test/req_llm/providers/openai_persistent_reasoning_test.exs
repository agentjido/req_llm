defmodule ReqLLM.Providers.OpenAIPersistentReasoningTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Error}
  alias ReqLLM.OpenAI.Responses
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @astra %{provider: :openai, id: "gpt-6.3-astra"}
  @clock %{"type" => "clock"}
  @reasoning %{"experimental" => %{"persistent" => %{"deadline" => "24h"}}}
  @mode %{
    "supported" => true,
    "apis" => ["responses"],
    "constraints" => %{"omit" => ["reasoning.effort"]},
    "provider" => %{"body" => %{"reasoning" => @reasoning, "tools" => [@clock]}}
  }
  @opts [api_key: "local-test-key", provider_options: [persistent_reasoning: true]]

  test "explicit Astra specs use Responses with the five fixed efforts and no implicit clock" do
    for effort <- ~w(low medium high xhigh max) do
      assert {:ok, request} =
               OpenAI.prepare_request(:chat, @astra, "Hello",
                 api_key: "local-test-key",
                 reasoning_effort: effort,
                 max_tokens: 1024
               )

      assert request.url.path == "/responses"
      body = Jason.decode!(OpenAI.encode_body(request).body)
      assert body["reasoning"] == %{"effort" => effort}
      assert body["max_output_tokens"] == 1024
      refute Map.has_key?(body, "tools")
    end

    for effort <- [:none, :minimal, :persistent] do
      assert {:error, %Error.Invalid.Parameter{}} =
               OpenAI.prepare_request(:chat, @astra, "Hello", reasoning_effort: effort)
    end
  end

  test "catalog mode works across HTTP, SSE and WebSocket while preserving other settings" do
    model = catalog_model(@mode)
    context = Context.new([Context.user("Review the schedule")])

    opts = [
      api_key: "local-test-key",
      tools: [%{type: :web_search}, %{type: :function, name: "check_schedule"}],
      provider_options: [
        persistent_reasoning: true,
        reasoning_summary: :auto,
        store: false,
        include: ["web_search_call.action.sources"]
      ]
    ]

    assert {:ok, request} = OpenAI.prepare_request(:chat, model, context, opts)
    assert {:ok, stream} = OpenAI.attach_stream(model, context, opts, ReqLLM.Finch)
    assert {:ok, socket} = OpenAI.attach_websocket_stream(model, context, opts)

    for json <- [OpenAI.encode_body(request).body, stream.body, hd(socket.initial_messages)] do
      body = Jason.decode!(json)
      assert body["model"] == "gpt-6.3-astra"
      assert body["reasoning"] == Map.put(@reasoning, "summary", "auto")
      assert body["include"] == ["web_search_call.action.sources", "reasoning.encrypted_content"]

      assert [
               %{"type" => "web_search"},
               %{"type" => "function", "name" => "check_schedule"},
               @clock
             ] = body["tools"]
    end
  end

  test "background submission keeps one clock and the previous response ID" do
    Req.Test.expect(__MODULE__, fn conn ->
      {:ok, json, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(json)
      assert body["background"]
      assert body["previous_response_id"] == "resp_prior"
      assert body["reasoning"] == @reasoning
      assert body["tools"] == [@clock]

      Req.Test.json(conn, %{id: "resp_next", status: "queued", model: @astra.id, output: []})
    end)

    opts = [
      api_key: "local-test-key",
      req_http_options: [plug: {Req.Test, __MODULE__}],
      tools: [%{type: :clock}],
      provider_options: [persistent_reasoning: true, previous_response_id: "resp_prior"]
    ]

    assert {:ok, %{id: "resp_next"}} = Responses.Background.submit(@astra, "Continue", opts)
  end

  test "rejects unsupported models, operations and conflicting effort before sending" do
    chat = Map.put(@astra, :extra, %{wire: %{protocol: "openai_chat"}})

    for model <- [
          chat,
          "openai:gpt-6-astra",
          catalog_model(%{"supported" => false}),
          catalog_model(%{@mode | "apis" => ["chat"]}),
          catalog_model(put_in(@mode, ["provider", "body", "tools"], []))
        ] do
      assert {:error, %Error.Invalid.Parameter{parameter: message}} =
               OpenAI.prepare_request(:chat, model, "Hello", @opts)

      assert message =~ "persistent_reasoning"
    end

    assert {:error, %Error.Invalid.Parameter{}} =
             OpenAI.prepare_request(:compact, @astra, "Hello", @opts)

    for opts <- [[reasoning_effort: :max], [reasoning: true]] do
      assert {:error, %Error.Invalid.Parameter{parameter: message}} =
               OpenAI.prepare_request(:chat, @astra, "Hello", opts ++ @opts)

      assert message =~ "reasoning_effort"
    end
  end

  test "catalog support takes precedence over name inference and is opt-in" do
    model = %{catalog_model(@mode) | id: "custom-astra", provider_model_id: "custom-astra"}
    assert {:ok, request} = OpenAI.prepare_request(:chat, model, "Hello", @opts)
    assert Jason.decode!(OpenAI.encode_body(request).body)["reasoning"] == @reasoning

    assert {:ok, request} =
             OpenAI.prepare_request(:chat, model, "Hello",
               api_key: "local-test-key",
               provider_options: [persistent_reasoning: false]
             )

    body = Jason.decode!(OpenAI.encode_body(request).body)
    refute Map.has_key?(body, "reasoning")
    refute Map.has_key?(body, "tools")
  end

  test "native WebSocket requests require the clock and fixed deadline without effort" do
    session = %Responses.Session{pid: self(), model: ReqLLM.model!(@astra)}
    payload = %{"reasoning" => @reasoning, "tools" => [@clock]}

    for invalid <- [
          Map.delete(payload, "tools"),
          Map.put(payload, "truncation", "auto"),
          put_in(payload, ["reasoning", "experimental", "persistent", "deadline"], "2h"),
          put_in(payload, ["reasoning", "effort"], "high")
        ] do
      assert {:error, %Error.Invalid.Parameter{}} = Responses.response_create(session, invalid)
    end
  end

  test "a native configuration update can renew the deadline with the hosted clock" do
    update = %{"type" => "configuration_update", "reasoning" => @reasoning}
    body = %{"input" => [update], "reasoning" => @reasoning, "tools" => [@clock]}
    assert OpenAI.Astra.validate_body!(body, @astra.id) == body

    assert_raise Error.Invalid.Parameter, fn ->
      OpenAI.Astra.validate_body!(
        %{body | "input" => [put_in(update, ["reasoning", "effort"], "high")]},
        @astra.id
      )
    end
  end

  test "stateless replay preserves timing items in order without local clock calls" do
    model = ReqLLM.model!(@astra)
    context = Context.new([Context.user("Review the schedule")])

    items = [
      %{"type" => "reasoning_deadline", "deadline" => "2026-12-15T00:00:00Z"},
      %{"type" => "reasoning", "id" => "rs_1", "encrypted_content" => "opaque", "summary" => []},
      %{"type" => "current_time_reminder", "current_time" => "2026-12-14T00:00:00Z"},
      %{"type" => "clock_call", "call_id" => "call_1"},
      %{"type" => "clock_call_output", "call_id" => "call_1", "output" => "2026-12-14T00:10:00Z"}
    ]

    body = %{"model" => model.id, "id" => "resp_1", "status" => "completed", "output" => items}
    assert {:ok, request} = OpenAI.prepare_request(:chat, model, context, @opts)

    {_, %{body: buffered}} =
      ResponsesAPI.decode_response({request, %Req.Response{status: 200, body: body}})

    chunks =
      Enum.flat_map(items, fn item ->
        ResponsesAPI.decode_stream_event(
          %{data: %{"type" => "response.output_item.done", "item" => item}},
          model
        )
      end)

    terminal =
      ResponsesAPI.decode_stream_event(
        %{data: %{"type" => "response.completed", "response" => body}},
        model
      )

    assert {:ok, streamed} =
             ResponsesAPI.ResponseBuilder.build_response(chunks ++ terminal, %{},
               model: model,
               context: context
             )

    for response <- [buffered, streamed] do
      assert response.message.tool_calls in [nil, []]
      assert response.message.metadata.responses_replay.items == items

      assert [_user | ^items] =
               ResponsesAPI.encode_input_items(response.context, model.id, :openai, true)
    end
  end

  defp catalog_model(mode) do
    ReqLLM.model!(
      Map.put(@astra, :extra, %{
        "wire" => %{"protocol" => "openai_responses"},
        "experimental" => %{"modes" => %{"persistent" => mode}}
      })
    )
  end
end

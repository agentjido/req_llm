defmodule ReqLLM.Providers.OpenAIPersistentReasoningTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Error}
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.OpenAI.Responses
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Providers.OpenAI.ResponsesAPI
  alias ReqLLM.Test.Helpers

  @model_spec "openai:gpt-6.3-astra"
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

      assert request.url == "/responses"
      body = Helpers.decoded_request_body(request)
      assert body["reasoning"] == %{"effort" => effort}
      assert body["max_output_tokens"] == 1024
      refute Map.has_key?(body, "tools")
    end

    for effort <- [:none, :minimal, :persistent] do
      assert {:error, %Error.Invalid.Parameter{}} =
               OpenAI.prepare_request(:chat, @astra, "Hello", reasoning_effort: effort)
    end
  end

  test "the public model name resolves pricing and persistent reasoning from LLMDB" do
    assert {:ok, catalog} = LLMDB.model(@model_spec)
    model = ReqLLM.model!(@model_spec)
    assert model.pricing == catalog.pricing
    assert @mode = get_in(model.extra, ["experimental", "modes", "persistent"])

    usage = %{input_tokens: 1_000, output_tokens: 100}
    context = %{api: "responses", service_tier: "default", regional_processing: false}

    assert {:ok, %{input_cost: input, output_cost: output}} =
             ReqLLM.Billing.calculate(usage, model, context)

    assert is_number(input) and input > 0
    assert is_number(output) and output > 0

    assert {:ok, request} = OpenAI.prepare_request(:chat, model, "Hello", @opts)
    assert request.url == "/responses"
    body = Helpers.decoded_request_body(request)
    assert body["model"] == @astra.id
    assert body["reasoning"] == @reasoning
    assert body["tools"] == [@clock]
  end

  test "catalog mode works across HTTP, SSE and WebSocket while preserving other settings" do
    model = ReqLLM.model!(@model_spec)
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

    assert {:ok, stream} =
             OpenAI.prepare_request(:chat, model, context, Keyword.put(opts, :stream, true))

    assert {:ok, socket} = OpenAI.attach_websocket_stream(model, context, opts)

    for body <- [
          Helpers.decoded_request_body(request),
          Helpers.decoded_request_body(stream),
          Jason.decode!(hd(socket.initial_messages))
        ] do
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
    HTTPTest.expect(__MODULE__, fn request ->
      body = Helpers.decoded_request_body(request)
      assert body["background"]
      assert body["previous_response_id"] == "resp_prior"
      assert body["reasoning"] == @reasoning
      assert body["tools"] == [@clock]

      HTTPTest.json(%{id: "resp_next", status: "queued", model: @astra.id, output: []})
    end)

    opts = [
      api_key: "local-test-key",
      http_options: [adapter: {HTTPTest, __MODULE__}],
      tools: [%{type: :clock}],
      provider_options: [persistent_reasoning: true, previous_response_id: "resp_prior"]
    ]

    assert {:ok, %{id: "resp_next"}} = Responses.Background.submit(@model_spec, "Continue", opts)
  end

  test "rejects unsupported models, operations and conflicting effort before sending" do
    chat = Map.put(@astra, :extra, %{wire: %{protocol: "openai_chat"}})

    for model <- [
          chat,
          "openai:gpt-6-astra",
          %{@astra | id: "gpt-6.2-astra"},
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
    assert Helpers.decoded_request_body(request)["reasoning"] == @reasoning

    assert {:ok, request} =
             OpenAI.prepare_request(:chat, model, "Hello",
               api_key: "local-test-key",
               provider_options: [persistent_reasoning: false]
             )

    body = Helpers.decoded_request_body(request)
    refute Map.has_key?(body, "reasoning")
    refute Map.has_key?(body, "tools")
  end

  test "native WebSocket requests require the clock and fixed deadline without effort" do
    session = %Responses.Session{pid: self(), model: ReqLLM.model!(@astra)}
    payload = %{"reasoning" => @reasoning, "tools" => [@clock]}

    for invalid <- [
          Map.delete(payload, "tools"),
          Map.put(payload, "tools", [@clock, @clock]),
          Map.put(payload, "multi_agent", %{"enabled" => true}),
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

  test "native WebSocket requests reject conversations when starting or renewing persistent reasoning" do
    session = %Responses.Session{pid: self(), model: ReqLLM.model!(@astra)}
    update = %{"type" => "configuration_update", "reasoning" => @reasoning}

    for conversation <- ["conv_1", %{"id" => "conv_1"}],
        settings <- [%{"reasoning" => @reasoning}, %{"input" => [update]}] do
      payload = Map.merge(settings, %{"tools" => [@clock], "conversation" => conversation})

      assert {:error, %Error.Invalid.Parameter{parameter: message}} =
               Responses.response_create(session, payload)

      assert message =~ "conversation"
    end
  end

  test "stateless continuations replay hosted tools in order without a new timing item" do
    model = ReqLLM.model!(@astra)
    context = Context.new([Context.user("Check the schedule")])

    opts = [
      api_key: "local-test-key",
      provider_options: [persistent_reasoning: true, store: false],
      tools: [%{type: :web_search}, %{type: :function, name: "check_schedule"}]
    ]

    items = [
      %{"type" => "reasoning", "id" => "rs_1", "encrypted_content" => "first", "summary" => []},
      %{"type" => "web_search_call", "id" => "ws_1", "status" => "completed"},
      %{"type" => "reasoning", "id" => "rs_2", "encrypted_content" => "second", "summary" => []},
      %{
        "type" => "function_call",
        "id" => "fc_1",
        "call_id" => "call_1",
        "name" => "check_schedule",
        "arguments" => "{}"
      }
    ]

    body = %{"model" => model.id, "id" => "resp_2", "status" => "completed", "output" => items}
    assert {:ok, request} = OpenAI.prepare_request(:chat, model, context, opts)

    assert {:ok, buffered} =
             ResponsesAPI.decode_response(request, %HTTPResponse{status: 200, body: body})

    streamed = stream_response(model, context, opts, body)
    planned = planned_stream_response(model, context, opts, body)

    for response <- [buffered, streamed, planned] do
      follow_up = Context.append(response.context, Context.tool_result("call_1", "OK"))
      assert {:ok, next} = OpenAI.prepare_request(:chat, model, follow_up, opts)

      assert [%{"role" => "user"} | replayed] =
               Helpers.decoded_request_body(next)["input"]

      result = %{"type" => "function_call_output", "call_id" => "call_1", "output" => "OK"}
      assert replayed == items ++ [result]
    end
  end

  test "fixed effort does not enable full replay for hosted calls" do
    model = ReqLLM.model!(@astra)
    context = Context.new([Context.user("Find the schedule")])
    opts = [api_key: "local-test-key", reasoning_effort: :high, provider_options: [store: false]]
    items = [%{"type" => "web_search_call", "id" => "ws_1", "status" => "completed"}]
    body = %{"model" => model.id, "id" => "resp_1", "status" => "completed", "output" => items}
    assert {:ok, request} = OpenAI.prepare_request(:chat, model, context, opts)

    assert {:ok, buffered} =
             ResponsesAPI.decode_response(request, %HTTPResponse{status: 200, body: body})

    for response <- [buffered, stream_response(model, context, opts, body)] do
      refute Map.has_key?(response.message.metadata, :responses_replay)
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

    assert {:ok, buffered} =
             ResponsesAPI.decode_response(request, %HTTPResponse{status: 200, body: body})

    streamed = stream_response(model, context, @opts, body)

    for response <- [buffered, streamed] do
      assert response.message.tool_calls in [nil, []]
      assert response.message.metadata.responses_replay.items == items

      assert [_user | ^items] =
               ResponsesAPI.encode_input_items(response.context, model.id, :openai, true)
    end
  end

  test "background responses preserve hosted calls from the request or returned reasoning settings" do
    items = [%{"type" => "web_search_call", "id" => "ws_1", "status" => "completed"}]
    body = %{"model" => @astra.id, "id" => "resp_1", "status" => "completed", "output" => items}
    opts = [api_key: "local-test-key", http_options: [adapter: {HTTPTest, __MODULE__}]]

    HTTPTest.expect(__MODULE__, fn _request -> HTTPTest.json(body) end)

    HTTPTest.expect(__MODULE__, fn _request ->
      HTTPTest.json(Map.put(body, "reasoning", @reasoning))
    end)

    assert {:ok, submitted} =
             Responses.Background.submit(
               @astra,
               "Check the schedule",
               opts ++
                 [tools: [%{type: :web_search}], provider_options: [persistent_reasoning: true]]
             )

    assert {:ok, retrieved} = Responses.Background.retrieve(submitted.id, opts)
    assert retrieved.message.metadata.responses_replay.items == items
    assert submitted.message.metadata.responses_replay.items == items
  end

  defp stream_response(model, context, opts, body) do
    decoder =
      ReqLLM.Streaming.Decoder.new(provider_mod: OpenAI, model: model, provider_opts: opts)

    data = stream_data(body)
    assert {:ok, chunks, true, _decoder} = ReqLLM.Streaming.Decoder.decode(data, decoder)

    assert {:ok, response} =
             ResponsesAPI.ResponseBuilder.build_response(chunks, List.last(chunks).metadata,
               model: model,
               context: context
             )

    response
  end

  defp planned_stream_response(model, context, opts, body) do
    adapter = ReqLLM.Test.stream([stream_data(body)])
    opts = Keyword.put(opts, :http_options, adapter: adapter)
    assert {:ok, stream} = ReqLLM.stream_text(model, context, opts)
    assert {:ok, response} = ReqLLM.StreamResponse.to_response(stream)
    response
  end

  defp stream_data(body) do
    events =
      Enum.with_index(body["output"], fn item, index ->
        %{"type" => "response.output_item.done", "item" => item, "output_index" => index}
      end)

    terminal = %{"type" => "response.completed", "response" => body}
    Enum.map_join(events ++ [terminal], &"data: #{Jason.encode!(&1)}\n\n")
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

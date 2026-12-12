defmodule ReqLLM.TelemetryLifecycleContractTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  alias ReqLLM.HTTP.Request, as: HTTPRequest
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Test.TelemetryEvents

  defmodule SSEPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      case Keyword.fetch!(opts, :outcome) do
        :ok -> stream_success(conn, Keyword.get(opts, :reasoning, false))
        :fail -> stream_failure(conn)
      end
    end

    defp stream_success(conn, reasoning?) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      deltas =
        if reasoning? do
          [
            %{"role" => "assistant", "reasoning" => "contract-private-thought"},
            %{"content" => "contract-private-response-text"}
          ]
        else
          [%{"role" => "assistant", "content" => "contract-private-response-text"}]
        end

      conn = Enum.reduce(deltas, conn, &send_event(&2, %{"delta" => &1}))

      conn =
        send_event(conn, %{
          "delta" => %{},
          "finish_reason" => "stop",
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
        })

      {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
      conn
    end

    defp send_event(conn, %{"delta" => delta} = event) do
      choice =
        %{"index" => 0, "delta" => delta}
        |> maybe_put("finish_reason", event["finish_reason"])

      payload =
        %{"id" => "contract-1", "model" => "contract-model", "choices" => [choice]}
        |> maybe_put("usage", event["usage"])

      {:ok, conn} = Plug.Conn.chunk(conn, "data: #{Jason.encode!(payload)}\n\n")
      conn
    end

    defp maybe_put(map, _key, nil), do: map
    defp maybe_put(map, key, value), do: Map.put(map, key, value)

    defp stream_failure(conn) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => %{"message" => "contract-failure"}}))
    end
  end

  @api_key "sk-contract-secret-key-0042"
  @prompt "contract-private-prompt-text"
  @response_text "contract-private-response-text"
  @thought "contract-private-thought"
  @secrets [@api_key, @prompt, @response_text, @thought]

  @stable_events [
    [:req_llm, :request, :start],
    [:req_llm, :request, :stop],
    [:req_llm, :request, :exception],
    [:req_llm, :token_usage]
  ]

  @experimental_events [
    [:req_llm, :request, :retry],
    [:req_llm, :reasoning, :start],
    [:req_llm, :reasoning, :update],
    [:req_llm, :reasoning, :stop],
    [:req_llm, :tool_call_args_lost]
  ]

  @start [:req_llm, :request, :start]
  @stop [:req_llm, :request, :stop]
  @exception [:req_llm, :request, :exception]
  @token_usage [:req_llm, :token_usage]
  @reasoning_start [:req_llm, :reasoning, :start]
  @reasoning_update [:req_llm, :reasoning, :update]
  @reasoning_stop [:req_llm, :reasoning, :stop]

  @request_base_types %{
    finish_reason: nil,
    http_status: nil,
    mode: :atom,
    model: LLMDB.Model,
    operation: :atom,
    provider: :atom,
    reasoning: :map,
    request_id: :binary,
    request_options: :map,
    request_started_system_time: :integer,
    request_summary: :map,
    response_summary: :map,
    server: :map,
    transport: :atom,
    usage: nil
  }

  @reasoning_event_types %{
    milestone: :atom,
    mode: :atom,
    model: LLMDB.Model,
    operation: :atom,
    provider: :atom,
    reasoning: :map,
    request_id: :binary,
    transport: :atom
  }

  @usage_token_types %{
    add_reasoning_to_cost: :boolean,
    billing_usage_complete: :boolean,
    cache_creation: :integer,
    cache_creation_tokens: :integer,
    cache_read_tokens: :integer,
    cache_write_tokens: :integer,
    cache_write_tokens_by_ttl: nil,
    cached_input: :integer,
    cached_tokens: :integer,
    image_usage: :map,
    input: :integer,
    input_includes_cached: :boolean,
    input_tokens: :integer,
    output: :integer,
    output_tokens: :integer,
    reasoning: :integer,
    reasoning_tokens: :integer,
    tool_usage: :map,
    tool_use_input_tokens: :integer,
    total_tokens: :integer,
    usage_reported: :map
  }

  @reasoning_keys [
    :channel,
    :content_bytes,
    :effective?,
    :effective_budget_tokens,
    :effective_effort,
    :effective_mode,
    :reasoning_tokens,
    :requested?,
    :requested_budget_tokens,
    :requested_effort,
    :requested_mode,
    :returned_content?,
    :supported?
  ]

  @request_summary %{image_part_count: 0, message_count: 1, text_bytes: 28, tool_call_count: 0}

  @disabled_reasoning %{
    channel: :none,
    content_bytes: 0,
    effective?: false,
    effective_budget_tokens: nil,
    effective_effort: nil,
    effective_mode: :disabled,
    reasoning_tokens: 0,
    requested?: false,
    requested_budget_tokens: nil,
    requested_effort: nil,
    requested_mode: :disabled,
    returned_content?: false,
    supported?: true
  }

  setup_all do
    TelemetryEvents.watch(ReqLLM.Telemetry.events(), 200)
  end

  setup do
    test_pid = self()
    handler_id = {__MODULE__, test_pid, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        ReqLLM.Telemetry.events(),
        &__MODULE__.forward_event/4,
        test_pid
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  def forward_event(name, measurements, metadata, test_pid) do
    send(test_pid, {:contract_event, self(), name, measurements, metadata})
  end

  describe "event inventory" do
    test "lists every public event as a literal" do
      assert ReqLLM.Telemetry.stable_events() == @stable_events
      assert ReqLLM.Telemetry.experimental_events() == @experimental_events
      assert ReqLLM.Telemetry.events() == @stable_events ++ @experimental_events
      assert length(ReqLLM.Telemetry.events()) == 9
    end

    test "every inventory event accepts a real handler" do
      attached_events =
        ReqLLM.Telemetry.events()
        |> Enum.filter(fn event ->
          Enum.any?(:telemetry.list_handlers(event), &(&1.config == self()))
        end)

      assert attached_events == ReqLLM.Telemetry.events()
    end
  end

  describe "buffered lifecycle" do
    test "a successful request emits start, token usage, then stop" do
      events = run_buffered(:ok)

      assert names(events) == [@start, @token_usage, @stop]

      start = event(events, @start)
      stop = event(events, @stop)
      token_usage = event(events, @token_usage)

      assert types(start.measurements) == %{system_time: :integer}
      assert types(start.metadata) == @request_base_types

      assert types(stop.measurements) == %{duration: :integer, system_time: :integer}

      assert types(stop.metadata) ==
               Map.merge(@request_base_types, %{
                 finish_reason: :atom,
                 http_status: :integer,
                 usage: :map
               })

      assert types(token_usage.measurements) == %{cost: nil, pricing: :map, tokens: :map}

      assert types(token_usage.metadata) == %{
               mode: :atom,
               model: LLMDB.Model,
               operation: :atom,
               provider: :atom,
               request_id: :binary,
               transport: :atom
             }

      assert same_request_id?(events)

      Enum.each([start, stop], fn %{metadata: metadata} ->
        assert metadata.mode == :sync
        assert metadata.transport == :finch
        assert metadata.operation == :chat
        assert metadata.provider == :openrouter
        assert metadata.request_summary == @request_summary
        assert metadata.request_options == %{max_retries: 0, stream?: false}

        assert metadata.server == %{
                 address: "openrouter.ai",
                 path: "/api/v1/chat/completions",
                 port: 443
               }
      end)

      assert start.metadata.response_summary == %{
               image_count: 0,
               object?: false,
               text_bytes: 0,
               thinking_bytes: 0,
               tool_call_count: 0
             }

      assert stop.metadata.response_summary == %{
               image_count: 0,
               object?: false,
               text_bytes: 30,
               thinking_bytes: 0,
               tool_call_count: 0
             }

      assert stop.metadata.finish_reason == :stop
      assert stop.metadata.http_status == 200
      assert token_usage.metadata.mode == :sync
      assert token_usage.metadata.transport == :finch
      refute Map.has_key?(start.metadata, :streaming)
      refute Map.has_key?(stop.metadata, :streaming)
    end

    test "the successful usage shape nests normalized tokens beside pricing" do
      events = run_buffered(:ok)
      stop = event(events, @stop)
      token_usage = event(events, @token_usage)

      assert types(stop.metadata.usage) == %{cost: nil, pricing: :map, tokens: :map}
      assert types(stop.metadata.usage.tokens) == @usage_token_types
      assert types(token_usage.measurements.tokens) == @usage_token_types
      assert token_usage.measurements == stop.metadata.usage

      assert Map.take(stop.metadata.usage.tokens, [:input, :output, :total_tokens, :reasoning]) ==
               %{input: 3, output: 2, total_tokens: 5, reasoning: 0}

      assert stop.metadata.usage.pricing == %{status: :unknown}
      assert stop.metadata.usage.cost == nil
    end

    test "a failed request emits start then exception without stop or token usage" do
      events = run_buffered(:fail)

      assert names(events) == [@start, @exception]

      exception = event(events, @exception)

      assert types(exception.measurements) == %{duration: :integer, system_time: :integer}

      assert types(exception.metadata) ==
               Map.merge(@request_base_types, %{
                 error: ReqLLM.Error.API.Request,
                 finish_reason: :atom,
                 http_status: :integer
               })

      assert same_request_id?(events)
      assert exception.metadata.finish_reason == :error
      assert exception.metadata.http_status == 500
      assert exception.metadata.mode == :sync
      assert exception.metadata.transport == :finch
      assert exception.metadata.usage == nil
      assert exception.metadata.response_summary.text_bytes == 0
      refute Map.has_key?(exception.metadata, :streaming)
    end

    test "all buffered events are emitted in the calling process" do
      events = run_buffered(:ok)
      assert Enum.all?(events, &(&1.pid == self()))
    end

    test "a reasoning request adds reasoning events around the same lifecycle" do
      events = run_buffered(:ok, reasoning: true)

      assert names(events) == [
               @start,
               @reasoning_start,
               @token_usage,
               @reasoning_update,
               @stop,
               @reasoning_stop
             ]

      assert types(event(events, @reasoning_start).measurements) == %{system_time: :integer}
      assert types(event(events, @reasoning_update).measurements) == %{system_time: :integer}

      assert types(event(events, @reasoning_stop).measurements) ==
               %{duration: :integer, system_time: :integer}

      Enum.each([@reasoning_start, @reasoning_update, @reasoning_stop], fn name ->
        assert types(event(events, name).metadata) == @reasoning_event_types
      end)

      assert Enum.map(
               [@reasoning_start, @reasoning_update, @reasoning_stop],
               &event(events, &1).metadata.milestone
             ) == [:request_started, :content_started, :stop]

      assert Enum.sort(Map.keys(event(events, @stop).metadata.reasoning)) == @reasoning_keys

      assert event(events, @stop).metadata.reasoning == %{
               channel: :content_only,
               content_bytes: 24,
               effective?: true,
               effective_budget_tokens: nil,
               effective_effort: :high,
               effective_mode: :enabled,
               reasoning_tokens: 0,
               requested?: true,
               requested_budget_tokens: nil,
               requested_effort: :high,
               requested_mode: :enabled,
               returned_content?: true,
               supported?: true
             }
    end
  end

  describe "streamed lifecycle" do
    test "a successful stream emits start, stop, then token usage" do
      events = run_streamed(:ok)

      assert names(events) == [@start, @stop, @token_usage]

      start = event(events, @start)
      stop = event(events, @stop)
      token_usage = event(events, @token_usage)

      assert types(start.measurements) == %{system_time: :integer}

      assert types(start.metadata) ==
               Map.put(@request_base_types, :streaming, :map)

      assert types(stop.measurements) == %{duration: :integer, system_time: :integer}

      assert types(stop.metadata) ==
               Map.merge(@request_base_types, %{
                 finish_reason: :atom,
                 http_status: :integer,
                 streaming: :map,
                 usage: :map
               })

      assert types(token_usage.measurements) == %{cost: nil, tokens: :map}

      assert types(token_usage.metadata) == %{
               mode: :atom,
               model: LLMDB.Model,
               operation: :atom,
               provider: :atom,
               request_id: :binary,
               transport: :atom
             }

      assert same_request_id?(events)

      Enum.each([start, stop], fn %{metadata: metadata} ->
        assert metadata.mode == :stream
        assert metadata.transport == :finch
        assert metadata.operation == :chat
        assert metadata.provider == :openrouter
        assert metadata.request_summary == @request_summary
        assert metadata.request_options == %{max_retries: 0, stream?: true}
        assert metadata.server.address == "127.0.0.1"
        assert metadata.server.path == "/chat/completions"
        assert is_integer(metadata.server.port)
        assert Enum.sort(Map.keys(metadata.server)) == [:address, :path, :port]
      end)

      assert start.metadata.streaming == %{first_chunk_at: nil, time_to_first_chunk: nil}

      assert types(stop.metadata.streaming) == %{
               first_chunk_at: :integer,
               time_to_first_chunk: :integer
             }

      assert start.metadata.response_summary == %{
               image_count: 0,
               object?: false,
               text_bytes: 0,
               thinking_bytes: 0,
               tool_call_count: 0
             }

      assert stop.metadata.response_summary == %{
               finish_reason: :stop,
               image_count: 0,
               object?: false,
               text_bytes: 30,
               thinking_bytes: 0,
               tool_call_count: 0
             }

      assert stop.metadata.finish_reason == :stop
      assert stop.metadata.http_status == 200
      assert token_usage.metadata.mode == :stream
      assert token_usage.metadata.transport == :finch
    end

    test "the successful usage shape is flat and carries pricing inside the token map" do
      events = run_streamed(:ok)
      stop = event(events, @stop)
      token_usage = event(events, @token_usage)

      assert types(stop.metadata.usage) == Map.put(@usage_token_types, :pricing, :map)
      assert types(token_usage.measurements.tokens) == Map.put(@usage_token_types, :pricing, :map)
      assert token_usage.measurements == %{tokens: stop.metadata.usage, cost: nil}

      assert Map.take(stop.metadata.usage, [:input, :output, :total_tokens, :reasoning]) ==
               %{input: 3, output: 2, total_tokens: 5, reasoning: 0}

      assert stop.metadata.usage.pricing == %{status: :unknown}
    end

    test "a failed stream emits start then exception without stop or token usage" do
      events = run_streamed(:fail)

      assert names(events) == [@start, @exception]

      exception = event(events, @exception)

      assert types(exception.measurements) == %{duration: :integer, system_time: :integer}

      assert types(exception.metadata) ==
               Map.merge(@request_base_types, %{
                 error: ReqLLM.Error.API.Request,
                 finish_reason: :atom,
                 http_status: :integer,
                 streaming: :map
               })

      assert same_request_id?(events)
      assert exception.metadata.finish_reason == :error
      assert exception.metadata.http_status == 500
      assert exception.metadata.mode == :stream
      assert exception.metadata.transport == :finch
      assert exception.metadata.usage == nil
      assert exception.metadata.streaming == %{first_chunk_at: nil, time_to_first_chunk: nil}
    end

    test "stream start is emitted in the caller and later events in another process" do
      events = run_streamed(:ok)

      assert event(events, @start).pid == self()
      refute event(events, @stop).pid == self()
      refute event(events, @token_usage).pid == self()
      assert event(events, @stop).pid == event(events, @token_usage).pid
    end

    test "a reasoning stream adds reasoning events around the same lifecycle" do
      events = run_streamed(:ok, reasoning: true)

      assert names(events) == [
               @start,
               @reasoning_start,
               @reasoning_update,
               @stop,
               @reasoning_stop,
               @token_usage
             ]

      assert types(event(events, @reasoning_start).measurements) == %{system_time: :integer}
      assert types(event(events, @reasoning_update).measurements) == %{system_time: :integer}

      assert types(event(events, @reasoning_stop).measurements) ==
               %{duration: :integer, system_time: :integer}

      Enum.each([@reasoning_start, @reasoning_update, @reasoning_stop], fn name ->
        assert types(event(events, name).metadata) == @reasoning_event_types
      end)

      assert Enum.map(
               [@reasoning_start, @reasoning_update, @reasoning_stop],
               &event(events, &1).metadata.milestone
             ) == [:request_started, :content_started, :stop]

      assert event(events, @stop).metadata.reasoning == %{
               channel: :content_only,
               content_bytes: 24,
               effective?: true,
               effective_budget_tokens: nil,
               effective_effort: :high,
               effective_mode: :enabled,
               reasoning_tokens: 0,
               requested?: true,
               requested_budget_tokens: nil,
               requested_effort: :high,
               requested_mode: :enabled,
               returned_content?: true,
               supported?: true
             }
    end
  end

  describe "differences between buffered and streamed telemetry" do
    test "event order differs for token usage and matches elsewhere" do
      buffered = names(run_buffered(:ok))
      streamed = names(run_streamed(:ok))

      assert buffered == [@start, @token_usage, @stop]
      assert streamed == [@start, @stop, @token_usage]
      assert Enum.sort(buffered) == Enum.sort(streamed)
      assert names(run_buffered(:fail)) == names(run_streamed(:fail))
    end

    test "request metadata keys differ only by the streaming key" do
      buffered = run_buffered(:ok)
      streamed = run_streamed(:ok)

      for name <- [@start, @stop] do
        buffered_keys = event(buffered, name).metadata |> Map.keys() |> MapSet.new()
        streamed_keys = event(streamed, name).metadata |> Map.keys() |> MapSet.new()

        assert MapSet.difference(streamed_keys, buffered_keys) == MapSet.new([:streaming])
        assert MapSet.difference(buffered_keys, streamed_keys) == MapSet.new([])
      end

      buffered_failure = run_buffered(:fail)
      streamed_failure = run_streamed(:fail)

      assert MapSet.difference(
               event(streamed_failure, @exception).metadata |> Map.keys() |> MapSet.new(),
               event(buffered_failure, @exception).metadata |> Map.keys() |> MapSet.new()
             ) == MapSet.new([:streaming])
    end

    test "measurement keys match for request events and differ for token usage" do
      buffered = run_buffered(:ok)
      streamed = run_streamed(:ok)

      for name <- [@start, @stop] do
        assert Map.keys(event(buffered, name).measurements) |> Enum.sort() ==
                 Map.keys(event(streamed, name).measurements) |> Enum.sort()
      end

      assert Map.keys(event(buffered, @token_usage).measurements) |> Enum.sort() ==
               [:cost, :pricing, :tokens]

      assert Map.keys(event(streamed, @token_usage).measurements) |> Enum.sort() ==
               [:cost, :tokens]
    end

    test "mode matches buffered vs stream while transport is finch" do
      buffered = event(run_buffered(:ok), @start).metadata
      streamed = event(run_streamed(:ok), @start).metadata

      assert {buffered.mode, buffered.transport} == {:sync, :finch}
      assert {streamed.mode, streamed.transport} == {:stream, :finch}
      assert buffered.request_options.stream? == false
      assert streamed.request_options.stream? == true
    end

    test "the response summary gains a finish reason only for streams" do
      buffered = event(run_buffered(:ok), @stop).metadata.response_summary
      streamed = event(run_streamed(:ok), @stop).metadata.response_summary

      assert Map.keys(streamed) -- Map.keys(buffered) == [:finish_reason]
      assert Map.keys(buffered) -- Map.keys(streamed) == []
      assert Map.delete(streamed, :finish_reason) == buffered
    end

    @tag suspected_defect: true
    test "the usage container differs in nesting and pricing placement" do
      buffered = event(run_buffered(:ok), @stop).metadata.usage
      streamed = event(run_streamed(:ok), @stop).metadata.usage

      assert Enum.sort(Map.keys(buffered)) == [:cost, :pricing, :tokens]
      assert Map.has_key?(streamed, :tokens) == false
      assert Map.has_key?(streamed, :pricing)
      assert Map.keys(streamed) -- Map.keys(buffered.tokens) == [:pricing]
      assert Map.keys(buffered.tokens) -- Map.keys(streamed) == []
    end

    test "the failure error term differs in shape" do
      buffered = event(run_buffered(:fail), @exception).metadata.error
      streamed = event(run_streamed(:fail), @exception).metadata.error

      assert %ReqLLM.Error.API.Request{status: 500} = buffered
      assert %ReqLLM.Error.API.Request{status: 500} = streamed

      assert buffered.response_body == %{"error" => %{"message" => "contract-failure"}}
      assert streamed.response_body == %{"message" => "contract-failure"}
      assert %ReqLLM.Error.API.Response{} = buffered.cause
      assert streamed.cause == nil
      assert buffered.request_body == nil
      assert streamed.request_body == nil
      assert is_list(buffered.headers)
      assert is_list(streamed.headers)
      assert buffered.retryable == nil
      assert streamed.retryable == true
    end

    test "reasoning event order differs by where token usage is emitted" do
      buffered = names(run_buffered(:ok, reasoning: true))
      streamed = names(run_streamed(:ok, reasoning: true))

      assert buffered -- streamed == []
      assert streamed -- buffered == []
      assert Enum.find_index(buffered, &(&1 == @token_usage)) == 2
      assert Enum.find_index(streamed, &(&1 == @token_usage)) == 5
    end

    @tag suspected_defect: true
    test "default max token request option is filled for buffered requests only" do
      model =
        ReqLLM.model!(%{
          provider: :openrouter,
          id: "contract/limited",
          limits: %{output: 4096, context: 8192}
        })

      buffered = event(run_buffered(:ok, model: model), @start).metadata.request_options
      streamed = event(run_streamed(:ok, model: model), @start).metadata.request_options

      assert buffered == %{max_retries: 0, max_tokens: 4096, stream?: false}
      assert streamed == %{max_retries: 0, stream?: true}
    end
  end

  describe "redaction and payload capture" do
    test "payload capture is off by default for buffered requests" do
      events = run_buffered(:ok, reasoning: true)

      assert_no_secrets(events)
      assert_no_payload_keys(events)
    end

    test "payload capture is off by default for streamed requests" do
      events = run_streamed(:ok, reasoning: true)

      assert_no_secrets(events)
      assert_no_payload_keys(events)
    end

    test "buffered raw capture adds sanitized payload containers and keeps credentials out" do
      events = run_buffered(:ok, reasoning: true, telemetry: [payloads: :raw])
      start = event(events, @start)
      stop = event(events, @stop)

      assert Enum.sort(Map.keys(start.metadata)) ==
               Enum.sort(Map.keys(@request_base_types) ++ [:request_payload, :response_payload])

      assert Enum.sort(Map.keys(stop.metadata)) ==
               Enum.sort(Map.keys(@request_base_types) ++ [:request_payload, :response_payload])

      assert start.metadata.response_payload == nil
      assert inspect(start.metadata.request_payload) =~ @prompt
      assert inspect(stop.metadata.response_payload) =~ @response_text
      assert_secret_absent(events, @api_key)
      assert_secret_absent(events, @thought)
      assert inspect(stop.metadata.response_payload) =~ "redacted"
    end

    test "streamed raw capture adds sanitized payload containers and keeps credentials out" do
      events = run_streamed(:ok, reasoning: true, telemetry: [payloads: :raw])
      start = event(events, @start)
      stop = event(events, @stop)

      assert Enum.sort(Map.keys(start.metadata)) ==
               Enum.sort(
                 Map.keys(@request_base_types) ++
                   [:request_payload, :response_payload, :streaming]
               )

      assert Enum.sort(Map.keys(stop.metadata)) ==
               Enum.sort(
                 Map.keys(@request_base_types) ++
                   [:request_payload, :response_payload, :streaming]
               )

      assert start.metadata.response_payload == nil
      assert inspect(start.metadata.request_payload) =~ @prompt
      assert inspect(stop.metadata.response_payload) =~ @response_text
      assert_secret_absent(events, @api_key)
      assert_secret_absent(events, @thought)
      assert inspect(stop.metadata.response_payload) =~ "redacted"
    end

    test "raw capture on a failed request adds payload keys with no response payload" do
      for runner <- [&run_buffered/2, &run_streamed/2] do
        events = runner.(:fail, telemetry: [payloads: :raw])
        exception = event(events, @exception)

        assert Map.has_key?(exception.metadata, :request_payload)
        assert exception.metadata.response_payload == nil
        assert inspect(exception.metadata.request_payload) =~ @prompt
        assert_secret_absent(events, @api_key)
      end
    end

    test "the exception error term of a buffered failure does not retain the request body" do
      events = run_buffered(:fail)
      error = event(events, @exception).metadata.error

      assert error.request_body == nil
      assert_secret_absent(events, @prompt)
      assert_secret_absent(events, @api_key)
    end

    test "raw capture preserves the encoded request body on a buffered failure error" do
      events = run_buffered(:fail, telemetry: [payloads: :raw])
      error = event(events, @exception).metadata.error

      assert IO.iodata_to_binary(error.request_body) =~ @prompt
      assert_secret_absent(events, @api_key)
    end

    test "nested cause request bodies are scrubbed when payloads are disabled and preserved when raw" do
      inner =
        ReqLLM.Error.API.Request.exception(
          reason: "inner failure",
          request_body: ~s({"prompt":"#{@prompt}"})
        )

      outer =
        ReqLLM.Error.API.Request.exception(
          reason: "outer failure",
          status: 500,
          request_body: ~s({"prompt":"#{@prompt}"}),
          cause: inner
        )

      default_context =
        ReqLLM.Telemetry.new_context(model(), [],
          operation: :chat,
          mode: :sync,
          transport: :finch
        )

      ReqLLM.Telemetry.exception_request(default_context, outer)
      default_events = finish(collect_events(), [default_context.request_id])
      default_error = event(default_events, @exception).metadata.error

      assert default_error.request_body == nil
      assert default_error.cause.request_body == nil
      assert_secret_absent(default_events, @prompt)

      raw_context =
        ReqLLM.Telemetry.new_context(model(), [telemetry: [payloads: :raw]],
          operation: :chat,
          mode: :sync,
          transport: :finch
        )

      ReqLLM.Telemetry.exception_request(raw_context, outer)
      raw_events = finish(collect_events(), [raw_context.request_id])
      raw_error = event(raw_events, @exception).metadata.error

      assert raw_error.request_body =~ @prompt
      assert raw_error.cause.request_body =~ @prompt
    end

    test "the exception error term of a streamed failure does not retain the request body" do
      events = run_streamed(:fail)

      assert_secret_absent(events, @prompt)
      assert_secret_absent(events, @api_key)
    end

    test "the global payload setting is restored after use" do
      ReqLLM.TestSupport.ApplicationConfig.put_env(telemetry: [payloads: :raw])
      events = run_buffered(:ok)
      assert Map.has_key?(event(events, @start).metadata, :request_payload)

      Application.delete_env(:req_llm, :telemetry)
      events = run_buffered(:ok)
      refute Map.has_key?(event(events, @start).metadata, :request_payload)
    end
  end

  describe "token usage event" do
    test "direct emission passes a nested usage map through as the measurements" do
      model = ReqLLM.model!(%{provider: :openrouter, id: "contract/direct"})
      usage = %{tokens: %{input: 3, output: 2, total_tokens: 5}, cost: 0.5, input_cost: 0.2}

      assert :ok = ReqLLM.Telemetry.emit_token_usage(model, usage, request_id: "direct-1")

      assert_receive {:contract_event, _pid, @token_usage, measurements, metadata}
      assert measurements == usage

      assert metadata == %{
               model: model,
               provider: :openrouter,
               request_id: "direct-1"
             }
    end

    test "direct emission wraps a flat usage map and copies cost fields" do
      model = ReqLLM.model!(%{provider: :openrouter, id: "contract/direct"})

      usage = %{
        input_tokens: 3,
        output_tokens: 2,
        total_cost: 0.5,
        input_cost: 0.2,
        output_cost: 0.3,
        reasoning_cost: 0.0
      }

      assert :ok =
               ReqLLM.Telemetry.emit_token_usage(model, usage,
                 request_id: "direct-2",
                 operation: :chat,
                 mode: :sync,
                 transport: :finch
               )

      assert_receive {:contract_event, _pid, @token_usage, measurements, metadata}

      assert measurements == %{
               tokens: usage,
               cost: 0.5,
               total_cost: 0.5,
               input_cost: 0.2,
               output_cost: 0.3,
               reasoning_cost: 0.0
             }

      assert metadata == %{
               model: model,
               provider: :openrouter,
               request_id: "direct-2",
               operation: :chat,
               mode: :sync,
               transport: :finch
             }
    end

    test "direct emission of nil usage emits nothing" do
      model = ReqLLM.model!(%{provider: :openrouter, id: "contract/direct"})

      assert :ok = ReqLLM.Telemetry.emit_token_usage(model, nil, request_id: "direct-3")
      refute_receive {:contract_event, _pid, @token_usage, _measurements, _metadata}, 50
    end
  end

  @disabled_with_enabled %{
    effective?: true,
    effective_mode: :enabled,
    requested?: true,
    requested_mode: :enabled
  }

  @reasoning_families [
    {"openai", ReqLLM.Providers.OpenAI,
     %{provider: :openai, id: "gpt-5", capabilities: %{reasoning: %{enabled: true}}},
     [api_key: "contract-key"], [reasoning_effort: :high],
     %{"reasoning" => %{"effort" => "high"}},
     %{requested_effort: :high, effective_effort: :high}},
    {"anthropic", ReqLLM.Providers.Anthropic,
     %{
       provider: :anthropic,
       id: "claude-sonnet-4-5",
       capabilities: %{reasoning: %{enabled: true}}
     }, [api_key: "contract-key"], [reasoning_effort: :high],
     %{"thinking" => %{"type" => "enabled", "budget_tokens" => 4096}},
     %{requested_effort: :high, effective_budget_tokens: 4096}},
    {"google", ReqLLM.Providers.Google,
     %{provider: :google, id: "gemini-2.5-pro", capabilities: %{reasoning: %{enabled: true}}},
     [api_key: "contract-key"], [reasoning_effort: :medium],
     %{"generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 8192}}},
     %{requested_effort: :medium, effective_budget_tokens: 8192}},
    {"alibaba", ReqLLM.Providers.Alibaba,
     %{provider: :alibaba, id: "qwen3-max", capabilities: %{reasoning: %{enabled: true}}},
     [api_key: "contract-key"], [enable_thinking: true, thinking_budget: 4096],
     %{"enable_thinking" => true, "thinking_budget" => 4096},
     %{requested_budget_tokens: 4096, effective_budget_tokens: 4096}},
    {"zenmux", ReqLLM.Providers.Zenmux,
     %{provider: :zenmux, id: "gpt-5", capabilities: %{reasoning: %{enabled: true}}},
     [api_key: "contract-key"], [provider_options: [reasoning: %{enable: true}]],
     %{"reasoning" => %{"enable" => true}}, %{}},
    {"zai thinking toggle", ReqLLM.Providers.Zai,
     %{provider: :zai, id: "glm-4.6", capabilities: %{reasoning: %{enabled: true}}},
     [api_key: "contract-key"], [provider_options: [thinking: %{type: "enabled"}]],
     %{"thinking" => %{"type" => "enabled"}}, %{}},
    {"anthropic on azure", ReqLLM.Providers.Azure,
     %{provider: :azure, id: "claude-sonnet-4-5", capabilities: %{reasoning: %{enabled: true}}},
     [
       api_key: "contract-key",
       base_url: "https://contract.openai.azure.com/openai",
       deployment: "d"
     ], [reasoning_effort: :high],
     %{"thinking" => %{"type" => "enabled", "budget_tokens" => 4096}},
     %{requested_effort: :high, effective_budget_tokens: 4096}},
    {"openai on azure", ReqLLM.Providers.Azure,
     %{provider: :azure, id: "o1", capabilities: %{reasoning: %{enabled: true}}},
     [
       api_key: "contract-key",
       base_url: "https://contract.openai.azure.com/openai",
       deployment: "d"
     ], [reasoning_effort: :high], %{"reasoning_effort" => "high"},
     %{requested_effort: :high, effective_effort: :high}},
    {"anthropic on vertex", ReqLLM.Providers.GoogleVertex,
     %{
       provider: :google_vertex,
       id: "claude-sonnet-4-5",
       capabilities: %{reasoning: %{enabled: true}}
     }, [access_token: "contract-token", project_id: "contract-project"],
     [reasoning_effort: :medium],
     %{"thinking" => %{"type" => "enabled", "budget_tokens" => 2048}},
     %{requested_effort: :medium, effective_budget_tokens: 2048}},
    {"gemini on vertex", ReqLLM.Providers.GoogleVertex,
     %{
       provider: :google_vertex,
       id: "gemini-2.5-pro",
       capabilities: %{reasoning: %{enabled: true}}
     }, [access_token: "contract-token", project_id: "contract-project"],
     [reasoning_effort: :high],
     %{"generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 16_384}}},
     %{requested_effort: :high, effective_budget_tokens: 16_384}},
    {"anthropic on bedrock", ReqLLM.Providers.AmazonBedrock,
     %{
       provider: :amazon_bedrock,
       id: "claude-sonnet-4-5",
       provider_model_id: "anthropic.claude-sonnet-4-5-20250929-v1:0",
       capabilities: %{reasoning: %{enabled: true}}
     }, [api_key: "contract-key", region: "us-east-1"], [reasoning_effort: :high],
     %{
       "additionalModelRequestFields" => %{
         "thinking" => %{"type" => "enabled", "budget_tokens" => 4096}
       }
     }, %{requested_effort: :high, effective_budget_tokens: 4096}}
  ]

  describe "reasoning metadata per provider family" do
    for {family, provider_mod, spec, base_opts, reasoning_opts, body, overrides} <-
          @reasoning_families do
      @provider_mod provider_mod
      @spec_attrs spec
      @base_opts base_opts
      @reasoning_opts reasoning_opts
      @body body
      @overrides overrides

      test "#{family} reports requested and effective reasoning from a prepared request" do
        expected = Map.merge(@disabled_reasoning, Map.merge(@disabled_with_enabled, @overrides))

        assert prepared_reasoning(@provider_mod, @spec_attrs, @base_opts ++ @reasoning_opts) ==
                 expected

        assert prepared_reasoning(@provider_mod, @spec_attrs, @base_opts) == @disabled_reasoning
      end

      test "#{family} reports the same reasoning from the model and request body alone" do
        expected = Map.merge(@disabled_reasoning, Map.merge(@disabled_with_enabled, @overrides))

        assert body_reasoning(@spec_attrs, @reasoning_opts, @body) == expected
        assert body_reasoning(@spec_attrs, [], %{}) == @disabled_reasoning
      end
    end

    test "a model without reasoning capability reports reasoning as unsupported" do
      spec = %{provider: :openai, id: "gpt-4o"}

      reasoning =
        body_reasoning(spec, [reasoning_effort: :high], %{"reasoning" => %{"effort" => "high"}})

      assert reasoning.supported? == false
      assert reasoning.effective? == false
      assert reasoning.effective_mode == :disabled
      assert reasoning.requested_mode == :enabled
    end
  end

  defp prepared_reasoning(provider_mod, spec, opts) do
    model = ReqLLM.model!(spec)
    {:ok, request} = provider_mod.prepare_request(:chat, model, "Hello", opts)

    encoded_request = materialize_request_body(request)

    attached =
      ReqLLM.Telemetry.attach_request(encoded_request, model, opts,
        operation: :chat,
        mode: :sync,
        transport: :finch
      )

    context = ReqLLM.Telemetry.request_context(attached)
    started = ReqLLM.Telemetry.start_request(context, encoded_request)
    request_id = started.request_id

    assert_receive {:contract_event, _pid, @start, _measurements,
                    %{request_id: ^request_id} = metadata}

    metadata.reasoning
  end

  defp body_reasoning(spec, opts, body) do
    model = ReqLLM.model!(spec)

    context =
      model
      |> ReqLLM.Telemetry.new_context(opts, operation: :chat)
      |> ReqLLM.Telemetry.start_request(body)

    request_id = context.request_id

    assert_receive {:contract_event, _pid, @start, _measurements,
                    %{request_id: ^request_id} = metadata}

    metadata.reasoning
  end

  defp materialize_request_body(%HTTPRequest{} = request) do
    cond do
      is_binary(request.body) ->
        request

      Map.has_key?(request.options, :json) ->
        %{request | body: Jason.encode!(request.options[:json])}

      true ->
        request
    end
  end

  defp run_buffered(outcome, opts \\ []) do
    stub_name = {__MODULE__.BufferedHTTP, System.unique_integer([:positive])}

    HTTPTest.stub(stub_name, fn _req ->
      buffered_response(outcome, Keyword.get(opts, :reasoning, false))
    end)

    request_opts =
      [
        api_key: @api_key,
        max_retries: 0,
        http_options: [adapter: {HTTPTest, stub_name}]
      ] ++ request_opts(opts)

    result = ReqLLM.generate_text(Keyword.get(opts, :model, model()), @prompt, request_opts)
    assert match?({:ok, _}, result) == (outcome == :ok)

    events = collect_events()

    request_ids =
      for %{name: @start, pid: pid} = e <- events, pid == self(), do: e.metadata.request_id

    finish(events, request_ids)
  end

  defp run_streamed(outcome, opts \\ []) do
    server =
      start_supervised!(
        {Bandit,
         plug: {SSEPlug, outcome: outcome, reasoning: Keyword.get(opts, :reasoning, false)},
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    request_opts =
      [base_url: "http://127.0.0.1:#{port}", api_key: @api_key, max_retries: 0] ++
        request_opts(opts)

    {:ok, response} =
      ReqLLM.stream_text(Keyword.get(opts, :model, model()), @prompt, request_opts)

    consume(response, outcome)

    events = collect_events()

    request_ids =
      for %{name: @start} = e <- events,
          e.metadata.server[:port] == port,
          do: e.metadata.request_id

    finish(events, request_ids)
  end

  defp finish(events, request_ids) do
    selected = Enum.filter(events, &(&1.metadata.request_id in request_ids))
    assert [_] = request_ids
    assert [_] = Enum.filter(selected, &terminal?/1)
    TelemetryEvents.complete(selected)
  end

  defp request_opts(opts) do
    reasoning = if Keyword.get(opts, :reasoning, false), do: [reasoning_effort: :high], else: []
    telemetry = if opts[:telemetry], do: [telemetry: opts[:telemetry]], else: []
    reasoning ++ telemetry
  end

  defp consume(response, outcome) do
    case outcome do
      :ok -> Enum.to_list(response.stream)
      :fail -> assert_raise ReqLLM.Error.API.Stream, fn -> Enum.to_list(response.stream) end
    end
  after
    :ok = ReqLLM.StreamResponse.close(response)
  end

  defp model do
    ReqLLM.model!(%{
      provider: :openrouter,
      id: "contract/no-pricing",
      capabilities: %{reasoning: %{enabled: true}}
    })
  end

  defp buffered_response(:ok, reasoning?) do
    message =
      %{"role" => "assistant", "content" => @response_text}
      |> then(fn message ->
        if reasoning?, do: Map.put(message, "reasoning", @thought), else: message
      end)

    HTTPTest.json(%{
      "id" => "contract-1",
      "model" => "contract-model",
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "stop"}],
      "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
    })
  end

  defp buffered_response(:fail, _reasoning?) do
    HTTPTest.json(500, %{"error" => %{"message" => "contract-failure"}})
  end

  defp collect_events(acc \\ []) do
    receive do
      {:contract_event, pid, name, measurements, metadata} ->
        collect_events([
          %{pid: pid, name: name, measurements: measurements, metadata: metadata} | acc
        ])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp terminal?(%{name: name}), do: name in [@stop, @exception]

  defp names(events), do: Enum.map(events, & &1.name)

  defp event(events, name) do
    [event] = Enum.filter(events, &(&1.name == name))
    event
  end

  defp same_request_id?(events) do
    events |> Enum.map(& &1.metadata.request_id) |> Enum.uniq() |> length() == 1
  end

  defp types(map), do: Map.new(map, fn {key, value} -> {key, type_of(value)} end)

  defp type_of(nil), do: nil
  defp type_of(value) when is_boolean(value), do: :boolean
  defp type_of(value) when is_atom(value), do: :atom
  defp type_of(value) when is_integer(value), do: :integer
  defp type_of(value) when is_float(value), do: :float
  defp type_of(value) when is_binary(value), do: :binary
  defp type_of(%module{}), do: module
  defp type_of(value) when is_map(value), do: :map
  defp type_of(value) when is_list(value), do: :list

  defp assert_no_secrets(events) do
    Enum.each(@secrets, &assert_secret_absent(events, &1))
  end

  defp assert_secret_absent(events, secret) do
    refute Enum.any?(
             events,
             &(inspect(&1, limit: :infinity, printable_limit: :infinity) =~ secret)
           ),
           "#{secret} appeared in telemetry"
  end

  defp assert_no_payload_keys(events) do
    Enum.each(events, fn event ->
      refute Map.has_key?(event.metadata, :request_payload)
      refute Map.has_key?(event.metadata, :response_payload)
    end)
  end
end

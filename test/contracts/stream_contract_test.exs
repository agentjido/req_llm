defmodule ReqLLM.StreamContractTest do
  @moduledoc """
  Stream, projection, terminal, and buffered parity contracts per protocol family.

  Every case sends fixed provider wire data from a loopback peer through the
  real provider request, Finch transport, StreamServer decode, and public
  result paths. Each family block maps to one reduction migration unit
  (roadmap V2-08 and V2-09A to V2-09D). The matrix is
  `docs/reference/v2-compatibility-matrix/streams.md`.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamEvent
  alias ReqLLM.StreamResponse
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.Test.StreamExpectations
  alias ReqLLM.ToolCall

  @moduletag contract: :public_api
  @moduletag :capture_log

  @families Fixtures.families()
  @scenarios Fixtures.scenarios()

  @canonical_usage_keys [
    :input_tokens,
    :output_tokens,
    :total_tokens,
    :reasoning_tokens,
    :cached_tokens,
    :cache_creation_tokens
  ]

  for family <- @families do
    @family family

    describe "#{family} chunk sequence" do
      for scenario <- @scenarios do
        @scenario scenario

        test "#{scenario} emits the pinned StreamChunk sequence" do
          chunks = @family |> start_stream(@scenario) |> Map.fetch!(:stream) |> Enum.to_list()

          assert Enum.map(chunks, &chunk_shape/1) == expected_chunks(@family, @scenario)
        end
      end
    end

    describe "#{family} projections" do
      for scenario <- @scenarios do
        @scenario scenario

        test "#{scenario} projections agree with the chunk sequence" do
          chunks = @family |> start_stream(@scenario) |> Map.fetch!(:stream) |> Enum.to_list()
          expected = semantics(@family, @scenario)
          projected_finish = projected_finish_reason(@family, @scenario)

          assert_chunk_projections(@family, @scenario, chunks, expected)
          assert_classification(@family, @scenario, expected, projected_finish)
          assert_events(@family, @scenario, expected, projected_finish)
          assert_materialization(@family, @scenario, expected)
        end
      end
    end

    describe "#{family} buffered and streamed parity" do
      for scenario <- @scenarios do
        @scenario scenario

        test "#{scenario} materialized stream equals the buffered response except pinned differences" do
          assert {:ok, streamed} =
                   @family |> start_stream(@scenario) |> StreamResponse.to_response()

          buffered = buffered_response(@family, @scenario)
          expected = StreamExpectations.differences(@family, @scenario)
          {streamed_keys, buffered_keys} = expected.usage_keys

          assert response_semantics(buffered) ==
                   buffered_semantics(@family, @scenario)

          assert response_semantics(streamed) == semantics(@family, @scenario)

          assert ReductionParity.compare(streamed, buffered).differences == expected
          assert usage_keys(streamed) == streamed_keys
          assert usage_keys(buffered) == buffered_keys
        end
      end
    end

    describe "#{family} terminal behavior" do
      test "metadata is available before consumption and the chunks still arrive afterward" do
        response = start_stream(@family, :text)

        assert StreamResponse.finish_reason(response) == :stop
        assert canonical_usage(StreamResponse.usage(response)) == semantics(@family, :text).usage

        assert response.stream |> Enum.to_list() |> Enum.map(&chunk_shape/1) ==
                 expected_chunks(@family, :text)

        :ok = StreamResponse.close(response)
      end

      test "a provider error event surfaces as pinned" do
        expected = expected_provider_error(@family)

        raw_response = start_stream_events(@family, Fixtures.error_stream_events(@family))
        chunks = Enum.to_list(raw_response.stream)
        assert Enum.map(chunks, &chunk_shape/1) == expected.chunks
        metadata = StreamResponse.MetadataHandle.await(raw_response.metadata_handle)
        assert metadata.finish_reason == expected.finish_reason
        assert error_view(Map.get(metadata, :error)) == expected.error
        :ok = StreamResponse.close(raw_response)

        events =
          @family
          |> start_stream_events(Fixtures.error_stream_events(@family))
          |> StreamResponse.events()
          |> Enum.to_list()

        assert Enum.map(events, & &1.type) == expected.events
        assert Enum.count(events, &StreamEvent.terminal?/1) == 1

        result =
          @family
          |> start_stream_events(Fixtures.error_stream_events(@family))
          |> StreamResponse.to_response()

        assert_provider_result(@family, expected.error, List.last(events), result)
      end

      test "a transport failure after partial output raises from the raw stream and errors elsewhere" do
        events = Fixtures.truncated_stream_events(@family)
        owner = self()
        response = start_stream_events(@family, events, :truncated)

        error =
          assert_raise ReqLLM.Error.API.Stream, fn ->
            response.stream |> Stream.each(&send(owner, {:seen, &1})) |> Stream.run()
          end

        assert %Finch.TransportError{reason: :closed} = error.cause
        assert Enum.map(drain_seen(), &chunk_shape/1) == expected_truncated_chunks(@family)

        metadata = StreamResponse.MetadataHandle.await(response.metadata_handle)
        assert metadata.finish_reason == :error
        assert %Finch.TransportError{reason: :closed} = metadata.error
        :ok = StreamResponse.close(response)

        assert {:error, %ReqLLM.Error.API.Stream{cause: %Finch.TransportError{reason: :closed}}} =
                 @family
                 |> start_stream_events(events, :truncated)
                 |> StreamResponse.to_response()

        projected =
          @family
          |> start_stream_events(events, :truncated)
          |> StreamResponse.events()
          |> Enum.to_list()

        assert %StreamEvent{type: :error, data: %ReqLLM.Error.API.Stream{}} = List.last(projected)
        assert Enum.count(projected, &StreamEvent.terminal?/1) == 1
      end
    end

    describe "#{family} single consumer, cancellation, and cleanup" do
      test "a second enumeration exits after the completed server stops" do
        response = start_stream(@family, :text)
        server_ref = Process.monitor(stream_server(response))

        assert length(Enum.to_list(response.stream)) == length(expected_chunks(@family, :text))
        assert StreamResponse.finish_reason(response) == :stop
        assert_receive {:DOWN, ^server_ref, :process, _server, :normal}, 5_000

        assert {:noproc, {GenServer, :call, [_server, {:monitor_consumer, _consumer}, _timeout]}} =
                 catch_exit(Enum.to_list(response.stream))

        assert canonical_usage(StreamResponse.usage(response)) == semantics(@family, :text).usage
        assert :ok = StreamResponse.close(response)
        refute Process.alive?(response.metadata_handle)
      end

      test "halting enumeration cancels the server, metadata handle, and transport" do
        {response, peer} = start_held_stream(@family)
        server_ref = Process.monitor(stream_server(response))
        handle_ref = Process.monitor(response.metadata_handle)
        peer_ref = peer.ref
        assert_receive {:peer_sent, ^peer_ref}, 5_000

        assert [_first] = Enum.take(response.stream, 1)

        assert_receive {:DOWN, ^server_ref, :process, _server, :normal}, 5_000
        assert_receive {:DOWN, ^handle_ref, :process, _handle, :normal}, 5_000
        assert_receive {:peer_closed, ^peer_ref}, 5_000

        assert {:noproc, {GenServer, :call, [_handle, :await, :infinity]}} =
                 catch_exit(StreamResponse.usage(response))
      end

      test "close/1 before consumption releases the server, metadata handle, and transport" do
        {response, peer} = start_held_stream(@family)
        server_ref = Process.monitor(stream_server(response))
        handle_ref = Process.monitor(response.metadata_handle)
        peer_ref = peer.ref
        assert_receive {:peer_sent, ^peer_ref}, 5_000

        assert :ok = StreamResponse.close(response)
        assert :ok = StreamResponse.close(response)

        assert_receive {:DOWN, ^server_ref, :process, _server, :normal}, 5_000
        assert_receive {:DOWN, ^handle_ref, :process, _handle, :normal}, 5_000
        assert_receive {:peer_closed, ^peer_ref}, 5_000
      end
    end
  end

  describe "terminal events in a later transport read" do
    for family <- [:openai_chat, :anthropic] do
      @family family

      test "#{family} drops provider events read after the first terminal chunk" do
        events = Fixtures.stream_events(@family, :text)
        {first, second} = Enum.split(events, -1)
        content_type = Fixtures.stream_content_type(@family)

        peer =
          Fixtures.serve(
            {:stepwise, content_type, Fixtures.encode_stream(@family, first),
             Fixtures.encode_stream(@family, second)}
          )

        {:ok, response} =
          ReqLLM.stream_text(
            Fixtures.model(@family),
            "Say hello",
            Fixtures.request_options(@family, peer.url)
          )

        chunks =
          response.stream
          |> Stream.each(fn chunk ->
            if terminal_chunk?(chunk), do: send(peer.pid, {:peer_continue, peer.ref})
          end)
          |> Enum.to_list()

        assert Enum.map(chunks, &chunk_shape/1) ==
                 Enum.drop(expected_chunks(@family, :text), -1)

        assert StreamResponse.finish_reason(response) == :stop
        ref = peer.ref
        assert_receive {:peer_continued, ^ref}, 1_000
        :ok = StreamResponse.close(response)
      end
    end
  end

  defp assert_chunk_projections(family, scenario, chunks, expected) do
    content = for %StreamChunk{type: :content, text: text} <- chunks, do: text
    thinking = for %StreamChunk{type: :thinking, text: text} <- chunks, do: text
    tool_chunks = Enum.filter(chunks, &(&1.type == :tool_call))

    assert Enum.join(content) == expected.text
    assert Enum.join(thinking) == expected.thinking

    tokens = family |> start_stream(scenario) |> StreamResponse.tokens() |> Enum.to_list()
    assert tokens == content
    assert family |> start_stream(scenario) |> StreamResponse.text() == expected.text

    streamed_tool_chunks =
      family |> start_stream(scenario) |> StreamResponse.tool_calls() |> Enum.to_list()

    assert Enum.map(streamed_tool_chunks, &chunk_shape/1) ==
             Enum.map(tool_chunks, &chunk_shape/1)

    extracted = family |> start_stream(scenario) |> StreamResponse.extract_tool_calls()
    assert Enum.map(extracted, &{&1.name, &1.arguments}) == expected.tool_calls
  end

  defp assert_classification(family, scenario, expected, projected_finish) do
    classify_response = start_stream(family, scenario)
    classified = StreamResponse.classify(classify_response)

    assert Map.delete(classified, :tool_calls) == %{
             type: if(expected.tool_calls == [], do: :final_answer, else: :tool_calls),
             text: expected.text,
             thinking: expected.thinking,
             finish_reason: projected_finish
           }

    assert Enum.map(classified.tool_calls, &{&1.name, &1.arguments}) ==
             expected.tool_calls

    assert StreamResponse.finish_reason(classify_response) == projected_finish
    assert canonical_usage(StreamResponse.usage(classify_response)) == expected.usage
    :ok = StreamResponse.close(classify_response)
  end

  defp assert_events(family, scenario, expected, projected_finish) do
    events = family |> start_stream(scenario) |> StreamResponse.events() |> Enum.to_list()

    assert Enum.count(events, &StreamEvent.terminal?/1) == 1
    assert Enum.map(events, & &1.type) == expected_events(family, scenario)
    assert event_text(events, :text_delta) == expected.text
    assert event_text(events, :reasoning_delta) == expected.thinking

    assert for(%StreamEvent{type: :tool_call, data: data} <- events, do: tool_view(data)) ==
             expected.tool_calls

    assert [%StreamEvent{data: usage}] = Enum.filter(events, &(&1.type == :usage))
    assert canonical_usage(usage) == expected.usage

    assert %StreamEvent{type: :finish, data: %{finish_reason: ^projected_finish}} =
             List.last(events)
  end

  defp assert_materialization(family, scenario, expected) do
    assert {:ok, streamed} =
             family |> start_stream(scenario) |> StreamResponse.to_response()

    assert response_semantics(streamed) == expected

    owner = self()

    assert {:ok, processed} =
             family
             |> start_stream(scenario)
             |> StreamResponse.process_stream(on_chunk: &send(owner, {:seen, &1}))

    assert response_semantics(processed) == expected
    assert Enum.map(drain_seen(), &chunk_shape/1) == expected_chunks(family, scenario)
  end

  defp assert_provider_result(:google, nil, event, result) do
    assert %StreamEvent{type: :finish, data: %{finish_reason: :incomplete}} = event
    assert {:ok, %Response{} = response} = result
    assert response.finish_reason == :incomplete
    assert Response.text(response) == "Hel"
    assert response.usage == nil
  end

  defp assert_provider_result(family, expected, event, result)
       when family != :google and not is_nil(expected) do
    assert %StreamEvent{type: :error, data: data} = event
    assert error_view(data) == expected
    assert {:error, reason} = result
    assert error_view(reason) == expected
  end

  defp start_stream(family, scenario) do
    start_stream_events(family, Fixtures.stream_events(family, scenario), :stream, scenario)
  end

  defp start_stream_events(family, events, mode \\ :stream, scenario \\ :text) do
    {response, _peer} =
      Fixtures.serve_stream(family, events, Fixtures.scenario_options(scenario), mode)

    response
  end

  defp start_held_stream(family) do
    Fixtures.serve_stream(family, Fixtures.truncated_stream_events(family), [], :hold)
  end

  defp buffered_response(family, scenario) do
    Fixtures.buffered_response(
      family,
      Fixtures.buffered_body(family, scenario),
      Fixtures.scenario_options(scenario)
    )
  end

  defp stream_server(%StreamResponse{}) do
    {:links, links} = Process.info(self(), :links)

    [server] =
      Enum.filter(links, fn pid ->
        is_pid(pid) and Process.alive?(pid) and
          :proc_lib.translate_initial_call(pid) == {ReqLLM.StreamServer, :init, 1}
      end)

    server
  end

  defp drain_seen(acc \\ []) do
    receive do
      {:seen, chunk} -> drain_seen([chunk | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp terminal_chunk?(%StreamChunk{type: :meta, metadata: %{terminal?: true}}), do: true
  defp terminal_chunk?(_chunk), do: false

  defp chunk_shape(%StreamChunk{type: type, text: text} = chunk)
       when type in [:content, :thinking],
       do: {type, text, metadata_keys(chunk)}

  defp chunk_shape(%StreamChunk{type: :tool_call} = chunk),
    do: {:tool_call, {chunk.name, chunk.arguments}, metadata_keys(chunk)}

  defp chunk_shape(%StreamChunk{type: :meta, metadata: metadata} = chunk),
    do: {:meta, Map.take(metadata, [:finish_reason, :terminal?]), metadata_keys(chunk)}

  defp metadata_keys(%StreamChunk{metadata: metadata}), do: metadata |> Map.keys() |> Enum.sort()

  defp event_text(events, type) do
    events
    |> Enum.filter(&(&1.type == type))
    |> Enum.map_join(& &1.data)
  end

  defp tool_view(%ToolCall{} = call), do: {call.function.name, ToolCall.args_map(call)}
  defp tool_view(%{name: name, arguments: arguments}), do: {name, arguments}

  defp canonical_usage(usage), do: Map.take(usage || %{}, @canonical_usage_keys)

  defp usage_keys(%Response{usage: usage}), do: usage |> Map.keys() |> Enum.sort()

  defp response_semantics(%Response{} = response) do
    %{
      text: Response.text(response),
      thinking: Response.thinking(response),
      tool_calls: Enum.map(Response.tool_calls(response), &tool_view/1),
      finish_reason: response.finish_reason,
      usage: canonical_usage(response.usage)
    }
  end

  defp error_view(nil), do: nil
  defp error_view(reason) when is_binary(reason), do: reason

  defp error_view(%ReqLLM.Error.API.Request{} = error),
    do: {:api_request, error.reason, error.provider_code, error.response_body}

  defp base_usage do
    %{
      input_tokens: 4,
      output_tokens: 2,
      total_tokens: 6,
      reasoning_tokens: 0,
      cached_tokens: 0,
      cache_creation_tokens: 0
    }
  end

  defp detailed_usage(family) when family in [:anthropic, :bedrock_converse] do
    %{
      input_tokens: 10,
      output_tokens: 5,
      total_tokens: 15,
      reasoning_tokens: 0,
      cached_tokens: 3,
      cache_creation_tokens: 2
    }
  end

  defp detailed_usage(_family) do
    %{
      input_tokens: 10,
      output_tokens: 5,
      total_tokens: 15,
      reasoning_tokens: 2,
      cached_tokens: 3,
      cache_creation_tokens: 0
    }
  end

  defp semantics(family, scenario) do
    base = %{
      text: "Hello",
      thinking: "",
      tool_calls: [],
      finish_reason: :stop,
      usage: base_usage()
    }

    case scenario do
      :text ->
        base

      :reasoning ->
        %{base | thinking: "Think"}

      :tool_call ->
        %{
          base
          | text: "",
            tool_calls: [{"lookup", %{"q" => "elixir"}}],
            finish_reason: :tool_calls
        }

      :usage ->
        %{base | usage: detailed_usage(family)}
    end
  end

  defp buffered_semantics(:openai_chat, :reasoning) do
    semantics = semantics(:openai_chat, :reasoning)
    %{semantics | usage: %{semantics.usage | reasoning_tokens: 2}}
  end

  defp buffered_semantics(family, scenario), do: semantics(family, scenario)

  defp projected_finish_reason(family, :tool_call) when family in [:openai_responses, :google],
    do: :stop

  defp projected_finish_reason(family, scenario), do: semantics(family, scenario).finish_reason

  defp content(text), do: {:content, text, []}
  defp meta(values, keys), do: {:meta, values, keys}
  defp args_fragment, do: meta(%{}, [:tool_call_args])

  defp expected_chunks(:openai_chat, scenario) do
    body =
      case scenario do
        :text ->
          [content("Hel"), content("lo")]

        :reasoning ->
          [{:thinking, "Thi", []}, {:thinking, "nk", []}, content("Hello")]

        :tool_call ->
          [
            {:tool_call, {"lookup", %{}},
             [:id, :index, :invalid_arguments, :raw_arguments, :unparseable_arguments]},
            args_fragment(),
            args_fragment()
          ]

        :usage ->
          [content("Hello")]
      end

    body ++
      [
        meta(%{finish_reason: semantics(:openai_chat, scenario).finish_reason}, [
          :finish_reason,
          :response_id
        ]),
        meta(%{terminal?: true}, [:model, :response_id, :terminal?, :usage]),
        meta(%{terminal?: true}, [:terminal?])
      ]
  end

  defp expected_chunks(:openai_responses, scenario) do
    thinking_keys = [
      :encrypted?,
      :format,
      :item_id,
      :output_index,
      :provider,
      :provider_data,
      :signature,
      :summary_index
    ]

    terminal_keys = [:finish_reason, :provider_meta, :response_id, :terminal?, :usage]

    {body, terminal_keys} =
      case scenario do
        :text ->
          {[content("Hel"), content("lo")], terminal_keys}

        :reasoning ->
          {[
             {:thinking, "Thi", thinking_keys},
             {:thinking, "nk", thinking_keys},
             content("Hello")
           ], Enum.sort([:reasoning_details | terminal_keys])}

        :tool_call ->
          {[
             {:tool_call, {"lookup", %{}}, [:expects_arg_fragments, :id, :index]},
             args_fragment(),
             args_fragment()
           ], terminal_keys}

        :usage ->
          {[content("Hello")], terminal_keys}
      end

    body ++ [meta(%{finish_reason: :stop, terminal?: true}, terminal_keys)]
  end

  defp expected_chunks(:anthropic, scenario) do
    thinking_keys = [:encrypted?, :format, :provider, :provider_data, :signature]

    body =
      case scenario do
        :text ->
          [content(""), content("Hel"), content("lo")]

        :reasoning ->
          [
            {:thinking, "Thi", thinking_keys},
            {:thinking, "nk", thinking_keys},
            meta(%{}, [:reasoning_details]),
            content(""),
            content("Hello"),
            meta(%{}, [:anthropic_content_blocks])
          ]

        :tool_call ->
          [
            {:tool_call, {"lookup", %{}}, [:id, :index, :start]},
            args_fragment(),
            args_fragment()
          ]

        :usage ->
          [content(""), content("Hello")]
      end

    [meta(%{}, [:response_id, :response_model, :usage])] ++
      body ++
      [
        meta(%{}, [:provider_meta, :usage]),
        meta(
          %{finish_reason: semantics(:anthropic, scenario).finish_reason, terminal?: true},
          [:finish_reason, :provider_meta, :terminal?]
        ),
        meta(%{terminal?: true}, [:terminal?])
      ]
  end

  defp expected_chunks(:google, scenario) do
    body =
      case scenario do
        :text -> [content("Hel"), content("lo")]
        :reasoning -> [{:thinking, "Think", []}, content("Hello")]
        :tool_call -> [{:tool_call, {"lookup", %{"q" => "elixir"}}, [:id]}]
        :usage -> [content("Hello")]
      end

    body ++
      [
        meta(%{finish_reason: "stop", terminal?: true}, [
          :finish_reason,
          :finish_reason_raw,
          :model,
          :terminal?,
          :usage
        ])
      ]
  end

  defp expected_chunks(:bedrock_converse, scenario) do
    body =
      case scenario do
        :text ->
          [content("Hel"), content("lo")]

        :reasoning ->
          [
            {:thinking, "Thi", []},
            {:thinking, "nk", []},
            meta(%{}, [:reasoning_details]),
            content("Hello")
          ]

        :tool_call ->
          [
            {:tool_call, {"lookup", %{}}, [:id, :index, :start]},
            args_fragment(),
            args_fragment()
          ]

        :usage ->
          [content("Hello")]
      end

    body ++
      [
        meta(%{finish_reason: semantics(:bedrock_converse, scenario).finish_reason}, [
          :finish_reason
        ]),
        meta(%{}, [:usage])
      ]
  end

  defp expected_events(family, scenario) do
    output =
      case scenario do
        :text -> [:text_delta, :text_delta]
        :reasoning -> [:reasoning_delta, :reasoning_delta, :text_delta]
        :tool_call -> [:tool_call_start, :tool_call_delta, :tool_call_delta, :tool_call]
        :usage -> [:text_delta]
      end

    [:start] ++ family_events(family, scenario, output) ++ [:usage, :finish]
  end

  defp family_events(:anthropic, :text, _output),
    do: [:provider_event, :text_delta, :text_delta, :text_delta]

  defp family_events(:anthropic, :reasoning, _output),
    do: [
      :provider_event,
      :reasoning_delta,
      :reasoning_delta,
      :text_delta,
      :text_delta,
      :provider_event
    ]

  defp family_events(:anthropic, :usage, _output),
    do: [:provider_event, :text_delta, :text_delta]

  defp family_events(:anthropic, :tool_call, output), do: [:provider_event | output]

  defp family_events(:google, :reasoning, _output),
    do: [:reasoning_delta, :text_delta, :provider_event]

  defp family_events(:google, :tool_call, _output),
    do: [:tool_call_start, :provider_event, :tool_call]

  defp family_events(:google, _scenario, output), do: output ++ [:provider_event]
  defp family_events(_family, _scenario, output), do: output

  defp expected_provider_error(:openai_chat) do
    %{
      chunks: [
        content("Hel"),
        meta(%{finish_reason: :error, terminal?: true}, [:error, :finish_reason, :terminal?])
      ],
      finish_reason: :error,
      error: "overloaded",
      events: [:start, :text_delta, :error]
    }
  end

  defp expected_provider_error(:openai_responses) do
    %{
      chunks: [
        content("Hel"),
        meta(%{finish_reason: :error, terminal?: true}, [
          :error,
          :error_code,
          :finish_reason,
          :terminal?
        ])
      ],
      finish_reason: :error,
      error: "overloaded",
      events: [:start, :text_delta, :provider_event, :error]
    }
  end

  defp expected_provider_error(:anthropic) do
    %{
      chunks: [
        meta(%{}, [:response_id, :response_model, :usage]),
        content("Hel"),
        meta(%{finish_reason: :error, terminal?: true}, [:error, :finish_reason, :terminal?])
      ],
      finish_reason: :error,
      error:
        {:api_request, "overloaded", "overloaded_error",
         %{"message" => "overloaded", "type" => "overloaded_error"}},
      events: [:start, :provider_event, :text_delta, :usage, :error]
    }
  end

  defp expected_provider_error(:google) do
    %{
      chunks: [content("Hel")],
      finish_reason: :incomplete,
      error: nil,
      events: [:start, :text_delta, :finish]
    }
  end

  defp expected_provider_error(:bedrock_converse) do
    %{
      chunks: [
        content("Hel"),
        meta(%{finish_reason: :error, terminal?: true}, [:error, :finish_reason, :terminal?])
      ],
      finish_reason: :error,
      error: {:api_request, "overloaded", "throttlingException", %{"message" => "overloaded"}},
      events: [:start, :text_delta, :error]
    }
  end

  defp expected_truncated_chunks(:anthropic),
    do: [meta(%{}, [:response_id, :response_model, :usage]), content("Hel")]

  defp expected_truncated_chunks(_family), do: [content("Hel")]
end

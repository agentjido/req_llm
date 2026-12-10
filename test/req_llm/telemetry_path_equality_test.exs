defmodule ReqLLM.TelemetryPathEqualityTest do
  @moduledoc """
  Pins the complete ordered telemetry sequence of buffered and streamed
  requests to a snapshot recorded from the code before V2-13C.

  Every request runs through the real provider, Req or Finch transport,
  StreamServer, and telemetry paths against a loopback peer. A handler on
  every event the library emits records `{event, process, measurements,
  metadata}` in order. Values that are nondeterministic by nature (times,
  durations, request ids, generated response ids, ports, pids, references,
  functions) are replaced by a type tag before comparison. Emitting processes
  are numbered in order of appearance; the test process is `:caller`. Error
  stacktrace frames in this test file lose their line number, so an edit to
  the test does not change the snapshot.

  Set `REQ_LLM_TELEMETRY_SNAPSHOT=write` to record the snapshot again.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures

  @moduletag :capture_log

  @snapshot_path Path.expand("../support/fixtures/telemetry_path/sequences.term", __DIR__)

  @start [:req_llm, :request, :start]
  @stop [:req_llm, :request, :stop]
  @exception [:req_llm, :request, :exception]

  @time_keys [
    :system_time,
    :duration,
    :request_started_system_time,
    :first_chunk_at,
    :time_to_first_chunk,
    :started_at,
    :reasoning_started_at,
    :req_llm_attempt_started_at
  ]

  @families [
    :openai_chat,
    :openai_responses,
    :anthropic,
    :google,
    :bedrock_converse,
    :third_party
  ]

  @buffered_scenarios [
    :text,
    :reasoning,
    :tool_call,
    :object,
    :usage,
    :usage_absent,
    :raw_payloads,
    :retry_429,
    :http_500,
    :transport_error
  ]

  @streamed_scenarios [
    :text,
    :reasoning,
    :tool_call,
    :object,
    :usage,
    :usage_absent,
    :usage_late,
    :raw_payloads,
    :retry_429,
    :http_500,
    :transport_error,
    :provider_error,
    :cancelled,
    :truncated
  ]

  @operations [:embedding, :image, :rerank]

  defmodule ThirdPartyProvider do
    use ReqLLM.Provider,
      id: :telemetry_path_third_party,
      default_base_url: "https://third-party.telemetry-path.example/v1"
  end

  setup_all do
    ReqLLM.Providers.register!(ThirdPartyProvider)

    handler_id = {__MODULE__, make_ref()}
    {:ok, recorder} = Agent.start(fn -> [] end)

    :ok =
      :telemetry.attach_many(
        handler_id,
        ReqLLM.Telemetry.events(),
        &__MODULE__.record_event/4,
        recorder
      )

    write? = System.get_env("REQ_LLM_TELEMETRY_SNAPSHOT") == "write"
    {:ok, written} = Agent.start(fn -> %{} end)

    on_exit(fn ->
      :telemetry.detach(handler_id)
      ReqLLM.Providers.unregister(:telemetry_path_third_party)

      if write? do
        write_snapshot(Agent.get(written, & &1))
      end

      Agent.stop(written)
      Agent.stop(recorder)
    end)

    snapshot = if write?, do: nil, else: read_snapshot()

    %{recorder: recorder, snapshot: snapshot, written: written}
  end

  def record_event(name, measurements, metadata, recorder) do
    pid = self()
    Agent.update(recorder, &[{name, pid, measurements, metadata} | &1])
  end

  for family <- @families, scenario <- @buffered_scenarios do
    @family family
    @scenario scenario

    test "buffered #{family} #{scenario}", context do
      check(context, {:buffered, @family, @scenario}, fn -> run_buffered(@family, @scenario) end)
    end
  end

  for family <- @families, scenario <- @streamed_scenarios do
    @family family
    @scenario scenario

    test "streamed #{family} #{scenario}", context do
      check(context, {:streamed, @family, @scenario}, fn -> run_streamed(@family, @scenario) end)
    end
  end

  for operation <- @operations do
    @operation operation

    test "buffered #{operation}", context do
      check(context, {:buffered, @operation, :success}, fn -> run_operation(@operation) end)
    end
  end

  test "the snapshot holds every sequence of the matrix", %{snapshot: snapshot} do
    if snapshot do
      expected =
        length(@families) * (length(@buffered_scenarios) + length(@streamed_scenarios)) +
          length(@operations)

      assert map_size(snapshot) == expected
    end
  end

  defp check(%{recorder: recorder, snapshot: snapshot, written: written}, key, fun) do
    Agent.update(recorder, fn _events -> [] end)
    caller = self()
    fun.()
    sequence = recorded_sequence(recorder, caller)

    assert sequence != []

    if snapshot do
      assert Map.fetch!(snapshot, key) == sequence
    else
      Agent.update(written, &Map.put(&1, key, sequence))
    end
  end

  defp recorded_sequence(recorder, caller) do
    events = await_events(recorder, caller, 100)

    request_ids =
      events
      |> Enum.filter(fn {name, _pid, _measurements, _metadata} -> name == @start end)
      |> Enum.map(fn {_name, _pid, _measurements, metadata} -> metadata.request_id end)

    events
    |> Enum.filter(fn {_name, _pid, _measurements, metadata} ->
      not Map.has_key?(metadata, :request_id) or metadata.request_id in request_ids
    end)
    |> normalize_sequence(caller)
  end

  defp await_events(recorder, caller, attempts) do
    events = recorder |> Agent.get(& &1) |> Enum.reverse()

    cond do
      Enum.any?(events, &terminal?(&1, caller, events)) ->
        Process.sleep(100)
        recorder |> Agent.get(& &1) |> Enum.reverse()

      attempts == 0 ->
        events

      true ->
        Process.sleep(50)
        await_events(recorder, caller, attempts - 1)
    end
  end

  defp terminal?({name, _pid, _measurements, metadata}, _caller, events) do
    name in [@stop, @exception] and
      Enum.any?(events, fn {start, _pid, _m, start_metadata} ->
        start == @start and start_metadata.request_id == metadata.request_id
      end)
  end

  defp normalize_sequence(events, caller) do
    ids =
      events
      |> Enum.flat_map(fn {_name, _pid, _measurements, metadata} ->
        List.wrap(Map.get(metadata, :request_id))
      end)
      |> Enum.uniq()
      |> Enum.with_index(1)
      |> Map.new(fn {id, index} -> {id, "request_id:#{index}"} end)

    processes =
      events
      |> Enum.map(fn {_name, pid, _measurements, _metadata} -> pid end)
      |> Enum.uniq()
      |> Enum.with_index(1)
      |> Map.new(fn {pid, index} -> {pid, process_tag(pid, caller, index)} end)

    Enum.map(events, fn {name, pid, measurements, metadata} ->
      {name, Map.fetch!(processes, pid), normalize(measurements, ids), normalize(metadata, ids)}
    end)
  end

  defp process_tag(caller, caller, _index), do: :caller
  defp process_tag(_pid, _caller, index), do: "process:#{index}"

  defp normalize(%Splode.Stacktrace{}, _ids), do: :stacktrace

  defp normalize(map, ids) when is_map(map) do
    map
    |> Map.to_list()
    |> Map.new(fn {key, value} -> {key, normalize_entry(key, value, ids)} end)
  end

  defp normalize([head | tail], ids), do: [normalize(head, ids) | normalize(tail, ids)]

  defp normalize({module, function, arity, location}, ids)
       when is_atom(module) and is_list(location) do
    location =
      if List.starts_with?(List.wrap(location[:file]), ~c"test/"),
        do: Keyword.put(location, :line, :line),
        else: location

    {module, function, arity, normalize(location, ids)}
  end

  defp normalize(tuple, ids) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&normalize(&1, ids)) |> List.to_tuple()
  end

  defp normalize(binary, ids) when is_binary(binary) do
    case Map.fetch(ids, binary) do
      {:ok, tag} -> tag
      :error -> normalize_binary(binary)
    end
  end

  defp normalize(pid, _ids) when is_pid(pid), do: :pid
  defp normalize(ref, _ids) when is_reference(ref), do: :reference
  defp normalize(fun, _ids) when is_function(fun), do: :function
  defp normalize(port, _ids) when is_port(port), do: :port
  defp normalize(value, _ids), do: value

  defp normalize_entry(key, value, _ids) when key in @time_keys and is_integer(value),
    do: :integer

  defp normalize_entry(:port, value, _ids) when is_integer(value), do: :port
  defp normalize_entry(_key, value, ids), do: normalize(value, ids)

  defp normalize_binary(binary) do
    if String.valid?(binary) do
      binary
      |> then(&Regex.replace(~r/127\.0\.0\.1:\d+/, &1, "127.0.0.1:<port>"))
      |> then(&Regex.replace(~r/\A([a-z_]+)-\d+\z/, &1, "\\1-<generated_id>"))
    else
      binary
    end
  end

  defp read_snapshot do
    {snapshot, _binding} = @snapshot_path |> File.read!() |> Code.eval_string()
    drop_stacktraces(snapshot)
  end

  defp drop_stacktraces(%Splode.Stacktrace{}), do: :stacktrace

  defp drop_stacktraces(%_{} = struct),
    do: struct |> Map.from_struct() |> drop_stacktraces() |> then(&struct(struct.__struct__, &1))

  defp drop_stacktraces(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, drop_stacktraces(value)} end)

  defp drop_stacktraces([head | tail]), do: [drop_stacktraces(head) | drop_stacktraces(tail)]

  defp drop_stacktraces(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&drop_stacktraces/1) |> List.to_tuple()

  defp drop_stacktraces(value), do: value

  defp write_snapshot(sequences) do
    File.mkdir_p!(Path.dirname(@snapshot_path))

    content =
      inspect(sequences,
        pretty: true,
        limit: :infinity,
        printable_limit: :infinity,
        structs: false,
        charlists: :as_lists,
        width: 98
      )

    File.write!(@snapshot_path, content <> "\n")
  end

  defp run_buffered(family, scenario) do
    peer = serve(buffered_responses(family, scenario))
    url = peer_url(peer, scenario)

    case scenario do
      :object ->
        ReqLLM.generate_object(
          model(family, scenario),
          "Say hello",
          object_schema(),
          request_options(family, url, scenario)
        )

      _scenario ->
        ReqLLM.generate_text(
          model(family, scenario),
          "Say hello",
          request_options(family, url, scenario)
        )
    end
  end

  defp run_streamed(family, scenario) do
    peer = serve(streamed_responses(family, scenario))
    url = peer_url(peer, scenario)

    result =
      case scenario do
        :object ->
          ReqLLM.stream_object(
            model(family, scenario),
            "Say hello",
            object_schema(),
            request_options(family, url, scenario)
          )

        _scenario ->
          ReqLLM.stream_text(
            model(family, scenario),
            "Say hello",
            request_options(family, url, scenario)
          )
      end

    case result do
      {:ok, response} when scenario == :cancelled ->
        await_peer_sent(peer)
        Enum.take(response.stream, 1)

      {:ok, response} ->
        consume(response)

      error ->
        error
    end
  end

  defp run_operation(:embedding) do
    peer =
      serve([
        {:json, 200, [],
         %{
           "object" => "list",
           "data" => [%{"object" => "embedding", "index" => 0, "embedding" => [0.1, 0.2, 0.3]}],
           "model" => "text-embedding-3-small",
           "usage" => %{"prompt_tokens" => 2, "total_tokens" => 2}
         }}
      ])

    ReqLLM.embed(%{provider: :openai, id: "text-embedding-3-small"}, "hello",
      base_url: peer.url,
      api_key: "contract-key"
    )
  end

  defp run_operation(:image) do
    peer =
      serve([
        {:json, 200, [],
         %{
           "created" => 1_700_000_000,
           "data" => [%{"b64_json" => Base.encode64("png-bytes")}],
           "usage" => %{"input_tokens" => 5, "output_tokens" => 10, "total_tokens" => 15}
         }}
      ])

    ReqLLM.generate_image(%{provider: :openai, id: "gpt-image-1"}, "A cat",
      base_url: peer.url,
      api_key: "contract-key",
      max_retries: 0
    )
  end

  defp run_operation(:rerank) do
    peer =
      serve([
        {:json, 200, [],
         %{
           "id" => "rerank_1",
           "results" => [
             %{"index" => 1, "relevance_score" => 0.9},
             %{"index" => 0, "relevance_score" => 0.2}
           ],
           "meta" => %{"billed_units" => %{"search_units" => 1}}
         }}
      ])

    ReqLLM.rerank("cohere:rerank-v3.5",
      query: "rank",
      documents: ["one", "two"],
      base_url: peer.url,
      api_key: "contract-key",
      max_retries: 0
    )
  end

  defp consume(response) do
    Enum.to_list(response.stream)
  rescue
    error -> {:raised, error}
  catch
    :exit, reason -> {:exit, reason}
  end

  defp wire(:third_party), do: :openai_chat
  defp wire(family), do: family

  defp model(:third_party, scenario),
    do: with_reasoning(%{provider: :telemetry_path_third_party, id: "contract-third"}, scenario)

  defp model(family, scenario), do: with_reasoning(Fixtures.model(family), scenario)

  defp with_reasoning(model, :reasoning),
    do: Map.put(model, :capabilities, %{reasoning: %{enabled: true}})

  defp with_reasoning(model, _scenario), do: model

  defp request_options(family, url, scenario) do
    family
    |> wire()
    |> Fixtures.request_options(url)
    |> Keyword.merge(scenario_options(scenario))
  end

  defp scenario_options(:tool_call), do: Fixtures.scenario_options(:tool_call)
  defp scenario_options(:reasoning), do: [reasoning_effort: :high]
  defp scenario_options(:raw_payloads), do: [telemetry: [payloads: :raw]]
  defp scenario_options(:retry_429), do: [max_retries: 1]
  defp scenario_options(_scenario), do: []

  defp object_schema, do: [q: [type: :string, required: true]]

  defp buffered_responses(family, scenario) do
    case scenario do
      :retry_429 ->
        [rate_limited(), {:json, 200, [], buffered_body(family, :text)}]

      :http_500 ->
        [server_error()]

      :transport_error ->
        []

      _scenario ->
        [{:json, 200, [], buffered_body(family, scenario)}]
    end
  end

  defp buffered_body(family, :object),
    do: family |> wire() |> Fixtures.buffered_body(:tool_call) |> rename_tool()

  defp buffered_body(family, :usage_absent),
    do: family |> wire() |> Fixtures.buffered_body(:text) |> drop_usage()

  defp buffered_body(family, :raw_payloads), do: buffered_body(family, :text)

  defp buffered_body(family, scenario), do: family |> wire() |> Fixtures.buffered_body(scenario)

  defp streamed_responses(family, scenario) do
    wire = wire(family)
    content_type = Fixtures.stream_content_type(wire)

    case scenario do
      :retry_429 ->
        [rate_limited(), {:stream, content_type, stream_parts(wire, :text)}]

      :http_500 ->
        [server_error()]

      :transport_error ->
        []

      :provider_error ->
        [
          {:stream, content_type,
           Fixtures.encode_stream(wire, Fixtures.error_stream_events(wire))}
        ]

      :cancelled ->
        [
          {:hold, content_type,
           Fixtures.encode_stream(wire, Fixtures.truncated_stream_events(wire))}
        ]

      :truncated ->
        [
          {:truncated, content_type,
           Fixtures.encode_stream(wire, Fixtures.truncated_stream_events(wire))}
        ]

      _scenario ->
        [{:stream, content_type, stream_parts(wire, scenario)}]
    end
  end

  defp stream_parts(wire, scenario),
    do: Fixtures.encode_stream(wire, stream_events(wire, scenario))

  defp stream_events(wire, :object),
    do: wire |> Fixtures.stream_events(:tool_call) |> rename_tool()

  defp stream_events(wire, :usage_absent),
    do: wire |> Fixtures.stream_events(:text) |> drop_usage()

  defp stream_events(wire, :usage_late),
    do: wire |> Fixtures.stream_events(:usage) |> usage_last()

  defp stream_events(wire, :raw_payloads), do: Fixtures.stream_events(wire, :text)
  defp stream_events(wire, scenario), do: Fixtures.stream_events(wire, scenario)

  defp rename_tool("lookup"), do: "structured_output"
  defp rename_tool(list) when is_list(list), do: Enum.map(list, &rename_tool/1)

  defp rename_tool(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> rename_tool() |> List.to_tuple()

  defp rename_tool(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, rename_tool(v)} end)
  defp rename_tool(value), do: value

  defp drop_usage(list) when is_list(list), do: Enum.map(list, &drop_usage/1)

  defp drop_usage(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> drop_usage() |> List.to_tuple()

  defp drop_usage(map) when is_map(map) do
    map
    |> Map.drop(["usage", "usageMetadata"])
    |> Map.new(fn {k, v} -> {k, drop_usage(v)} end)
  end

  defp drop_usage(value), do: value

  defp usage_last(events) do
    index =
      events
      |> Enum.with_index()
      |> Enum.filter(fn {event, _index} -> carries_usage?(event) end)
      |> List.last()
      |> elem(1)

    {event, rest} = List.pop_at(events, index)
    rest ++ [event]
  end

  defp carries_usage?(event), do: drop_usage(event) != event

  defp rate_limited do
    {:json, 429, [{"retry-after", "0"}],
     %{"error" => %{"message" => "rate limited", "type" => "rate_limit_error"}}}
  end

  defp server_error do
    {:json, 500, [], %{"error" => %{"message" => "contract-failure", "type" => "server_error"}}}
  end

  defp peer_url(_peer, :transport_error), do: "http://127.0.0.1:#{closed_port()}"
  defp peer_url(peer, _scenario), do: peer.url

  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp await_peer_sent(%{ref: ref}) do
    receive do
      {:peer_sent, ^ref} -> :ok
    after
      5_000 -> :timeout
    end
  end

  defp serve(responses) do
    owner = self()
    ref = make_ref()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    pid =
      spawn(fn ->
        Enum.each(responses, fn response ->
          with {:ok, socket} <- :gen_tcp.accept(listener, 10_000) do
            read_request(socket, "")
            respond(socket, response, owner, ref)
            :gen_tcp.close(socket)
          end
        end)

        :gen_tcp.close(listener)
      end)

    :ok = :gen_tcp.controlling_process(listener, pid)
    %{url: "http://127.0.0.1:#{port}", ref: ref, pid: pid}
  end

  defp respond(socket, {:json, status, headers, body}, _owner, _ref) do
    encoded = Jason.encode!(body)

    header_lines = Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end)

    :gen_tcp.send(socket, [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason_phrase(status),
      "\r\ncontent-type: application/json\r\ncontent-length: ",
      Integer.to_string(byte_size(encoded)),
      "\r\n",
      header_lines,
      "connection: close\r\n\r\n",
      encoded
    ])
  end

  defp respond(socket, {:stream, content_type, parts}, _owner, _ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(parts))
    :gen_tcp.send(socket, "0\r\n\r\n")
  end

  defp respond(socket, {:truncated, content_type, parts}, _owner, _ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(parts))
  end

  defp respond(socket, {:hold, content_type, parts}, owner, ref) do
    send_stream_head(socket, content_type)
    send_chunk(socket, IO.iodata_to_binary(parts))
    send(owner, {:peer_sent, ref})
    :gen_tcp.recv(socket, 0, 10_000)
  end

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(429), do: "Too Many Requests"
  defp reason_phrase(500), do: "Internal Server Error"

  defp send_stream_head(socket, content_type) do
    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\ncontent-type: #{content_type}\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n"
    )
  end

  defp send_chunk(socket, part) do
    :gen_tcp.send(socket, [Integer.to_string(byte_size(part), 16), "\r\n", part, "\r\n"])
  end

  defp read_request(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        read_body(socket, rest, content_length(head))

      [_partial] ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, data} -> read_request(socket, acc <> data)
          _error -> :ok
        end
    end
  end

  defp content_length(head) do
    case Regex.run(~r/content-length:\s*(\d+)/i, head) do
      [_, length] -> String.to_integer(length)
      _ -> 0
    end
  end

  defp read_body(_socket, body, length) when byte_size(body) >= length, do: :ok

  defp read_body(socket, body, length) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> read_body(socket, body <> data, length)
      _error -> :ok
    end
  end
end

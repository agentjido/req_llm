defmodule ReqLLM.TelemetryLeftoverEqualityTest.OldChunkAccumulatorFinalize do
  @moduledoc false

  require Logger

  @argument_flag_keys [
    :invalid_arguments,
    :unparseable_arguments,
    :raw_arguments,
    :decoded_arguments
  ]

  def finalize_tool_calls_for_response(%ReqLLM.Provider.ChunkAccumulator{
        tool_calls: tool_calls,
        arg_fragments: fragments,
        tool_call_metadata: metadata
      }) do
    tool_calls
    |> Enum.reverse()
    |> Enum.map(&(merge_tool_call_metadata(&1, metadata) |> response_tool_call(fragments)))
  end

  defp merge_tool_call_metadata(tool_call, by_index) do
    case Map.get(by_index, tool_call.index) do
      nil -> tool_call
      updates -> Map.update(tool_call, :metadata, updates, &Map.merge(&1, updates))
    end
  end

  defp response_tool_call(tool_call, fragments) do
    case Map.get(fragments, tool_call.index) do
      nil ->
        if Map.get(tool_call, :expects_arg_fragments, false) do
          args_lost(tool_call, :missing_fragments)
        else
          drop_accumulator_fields(tool_call)
        end

      iodata ->
        json = IO.iodata_to_binary(iodata)
        response_tool_call_from_json(tool_call, json)
    end
  end

  defp response_tool_call_from_json(tool_call, "") do
    drop_accumulator_fields(tool_call)
  end

  defp response_tool_call_from_json(tool_call, json) do
    case Jason.decode(json) do
      {:ok, args} ->
        tool_call
        |> Map.put(:arguments, args)
        |> put_argument_flags(json, args)
        |> drop_accumulator_fields()

      {:error, _} ->
        args_lost(tool_call, :json_decode_error, json)
    end
  end

  defp put_argument_flags(tool_call, json, args) do
    metadata =
      tool_call
      |> Map.get(:metadata, %{})
      |> drop_leading_argument_flags()
      |> Map.merge(non_object_argument_flags(json, args))

    if map_size(metadata) > 0 do
      Map.put(tool_call, :metadata, metadata)
    else
      Map.delete(tool_call, :metadata)
    end
  end

  defp drop_leading_argument_flags(%{invalid_arguments: true} = metadata) do
    Map.drop(metadata, @argument_flag_keys)
  end

  defp drop_leading_argument_flags(metadata), do: metadata

  defp non_object_argument_flags(_json, args) when is_map(args), do: %{}

  defp non_object_argument_flags(json, args) do
    %{invalid_arguments: true, raw_arguments: json, decoded_arguments: args}
  end

  defp args_lost(tool_call, reason, json \\ nil) do
    metadata = %{
      tool_name: tool_call.name,
      tool_call_id: tool_call.id,
      reason: reason
    }

    :telemetry.execute([:req_llm, :tool_call_args_lost], %{count: 1}, metadata)
    Logger.warning(args_lost_message(metadata, json), Map.to_list(metadata))

    tool_call
    |> drop_accumulator_fields()
    |> Map.update(:metadata, %{error: {:args_lost, reason}}, fn existing ->
      Map.put(existing, :error, {:args_lost, reason})
    end)
  end

  defp drop_accumulator_fields(tool_call) do
    tool_call
    |> Map.delete(:index)
    |> Map.delete(:expects_arg_fragments)
  end

  defp args_lost_message(%{reason: reason, tool_name: tool_name, tool_call_id: tool_call_id}, nil) do
    "req_llm tool_call args_lost reason=#{reason} tool_name=#{tool_name} tool_call_id=#{tool_call_id}"
  end

  defp args_lost_message(
         %{reason: reason, tool_name: tool_name, tool_call_id: tool_call_id},
         json
       ) do
    "req_llm tool_call args_lost reason=#{reason} tool_name=#{tool_name} " <>
      "tool_call_id=#{tool_call_id} json_bytes=#{byte_size(json)}"
  end
end

defmodule ReqLLM.TelemetryLeftoverEqualityTest.OldTelemetryFinishReason do
  @moduledoc false

  def stream_finish_reason("stop"), do: :stop
  def stream_finish_reason("length"), do: :length
  def stream_finish_reason("tool_use"), do: :tool_calls
  def stream_finish_reason("tool_calls"), do: :tool_calls
  def stream_finish_reason("cancelled"), do: :cancelled
  def stream_finish_reason("incomplete"), do: :incomplete
  def stream_finish_reason(finish_reason), do: finish_reason

  def normalize_finish_reason(reason)
      when reason in [
             :stop,
             :length,
             :tool_calls,
             :content_filter,
             :error,
             :cancelled,
             :incomplete,
             :unknown
           ],
      do: reason

  def normalize_finish_reason("stop"), do: :stop
  def normalize_finish_reason("length"), do: :length
  def normalize_finish_reason("tool_calls"), do: :tool_calls
  def normalize_finish_reason("tool_use"), do: :tool_calls
  def normalize_finish_reason("content_filter"), do: :content_filter
  def normalize_finish_reason("cancelled"), do: :cancelled
  def normalize_finish_reason("incomplete"), do: :incomplete
  def normalize_finish_reason("error"), do: :error
  def normalize_finish_reason(_), do: nil
end

defmodule ReqLLM.TelemetryLeftoverEqualityTest.OldCodexRetry do
  @moduledoc false

  def should_retry?(request, %Req.TransportError{reason: reason})
      when reason in [:closed, :timeout, :econnrefused] do
    delay_for_retry(request)
  end

  def should_retry?(request, %Req.Response{status: status})
      when status in [429, 500, 502, 503, 504] do
    delay_for_retry(request)
  end

  def should_retry?(_request, _response_or_exception), do: false

  defp delay_for_retry(request) do
    retry_count = request.options[:retry_count] || 0
    {:delay, min(1_000 * trunc(:math.pow(2, retry_count)), 8_000)}
  end
end

defmodule ReqLLM.TelemetryLeftoverEqualityTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Provider.FinishReason
  alias ReqLLM.StreamChunk
  alias ReqLLM.TelemetryLeftoverEqualityTest.OldChunkAccumulatorFinalize
  alias ReqLLM.TelemetryLeftoverEqualityTest.OldCodexRetry
  alias ReqLLM.TelemetryLeftoverEqualityTest.OldTelemetryFinishReason

  require Logger

  @event [:req_llm, :tool_call_args_lost]

  defp tool_call(name, id, index, extra \\ %{}, arguments \\ %{}) do
    %StreamChunk{
      type: :tool_call,
      name: name,
      arguments: arguments,
      metadata: Map.merge(%{id: id, index: index}, extra)
    }
  end

  defp fragment(index, text) do
    %StreamChunk{type: :meta, metadata: %{tool_call_args: %{index: index, fragment: text}}}
  end

  defp lost_scenarios do
    [
      json_decode_error: [tool_call("get_weather", "call_a", 0), fragment(0, "not-json")],
      json_decode_error_partial: [
        tool_call("get_secret", "call_b", 0),
        fragment(0, ~s({"token":"secret-value"))
      ],
      missing_fragments: [tool_call("get_weather", "call_c", 0, %{start: true})],
      missing_fragments_flag: [
        tool_call("lookup", "call_d", 0, %{expects_arg_fragments: true})
      ],
      missing_fragments_string_flag: [
        tool_call("lookup", "call_e", 0, %{"args_fragment_expected?" => true})
      ],
      seeded_raw_then_bad: [
        tool_call("search", "call_f", 0, %{raw_arguments: "{"}),
        fragment(0, "\"q\":")
      ],
      existing_metadata_bad_json: [
        tool_call("search", "call_g", 0, %{thought_signature: "sig"}),
        fragment(0, "{broken")
      ],
      metadata_update_then_missing: [
        tool_call("search", "call_h", 0, %{start: true}),
        %StreamChunk{
          type: :meta,
          metadata: %{tool_call_metadata: %{index: 0, metadata: %{signature: "s1", id: "x"}}}
        }
      ],
      builtin_missing: [
        tool_call("web_search", "call_i", 0, %{start: true, builtin?: true})
      ],
      unicode_name: [tool_call("wetter_München", "call_ü", 0), fragment(0, "{\"a\":")],
      many_mixed: [
        tool_call("one", "call_1", 0),
        tool_call("two", "call_2", 1, %{start: true}),
        tool_call("three", "call_3", 2),
        tool_call("four", "call_4", 3),
        fragment(0, "{\"ok\":true}"),
        fragment(2, "[1,"),
        fragment(3, "\"str\"")
      ],
      string_keyed_id: [
        %StreamChunk{
          type: :tool_call,
          name: "f",
          arguments: %{},
          metadata: %{"id" => "call_str", "index" => 0, "start" => true}
        }
      ],
      generated_id: [
        %StreamChunk{type: :tool_call, name: "f", arguments: %{}, metadata: %{start: true}}
      ]
    ]
  end

  defp kept_scenarios do
    [
      direct_args: [tool_call("get_weather", "call_k1", 0, %{}, %{"city" => "NYC"})],
      valid_json: [tool_call("get_weather", "call_k2", 0), fragment(0, "{\"city\":\"NYC\"}")],
      empty_fragment: [tool_call("t", "call_k3", 0, %{start: true}), fragment(0, "")],
      non_object_json: [tool_call("t", "call_k4", 0), fragment(0, "[1,2]")],
      seeded_complete: [
        tool_call("t", "call_k5", 0, %{raw_arguments: "{\"a\""}),
        fragment(0, ":1}")
      ],
      no_tool_calls: [%StreamChunk{type: :content, text: "hi"}]
    ]
  end

  defp attach do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        @event,
        &__MODULE__.handle_event/4,
        test_pid
      )

    handler_id
  end

  def handle_event(event, measurements, metadata, pid) do
    Logger.warning("telemetry-marker #{inspect(metadata.tool_call_id)}")
    send(pid, {:emitted, event, measurements, metadata})
  end

  defp drain(acc) do
    receive do
      {:emitted, event, measurements, metadata} ->
        drain([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp log_lines(log) do
    log
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/(telemetry-marker .*|req_llm tool_call args_lost .*)$/, line) do
        [_, message] -> [message]
        nil -> []
      end
    end)
  end

  defp observe(finalize, acc) do
    handler_id = attach()

    try do
      {result, log} = with_log([level: :warning], fn -> finalize.(acc) end)
      {result, drain([]), log_lines(log)}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp run(chunks) do
    acc = ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks)
    old = observe(&OldChunkAccumulatorFinalize.finalize_tool_calls_for_response/1, acc)
    new = observe(&ChunkAccumulator.finalize_tool_calls_for_response/1, acc)
    {old, new}
  end

  describe "tool_call_args_lost emission" do
    test "the old emit and ReqLLM.Telemetry give equal events, logs, results, and order" do
      for {name, chunks} <- lost_scenarios() do
        {old, new} = run(chunks)
        {_old_result, old_events, old_log} = old

        assert old_events != [], "#{name}: scenario does not lose arguments"
        assert Enum.all?(old_events, fn {event, _, _} -> event == @event end)
        assert old == new, "#{name}: old and new differ"

        assert Enum.count(old_log, &String.starts_with?(&1, "telemetry-marker")) ==
                 length(old_events)

        assert old_log |> List.first() |> String.starts_with?("telemetry-marker"),
               "#{name}: event does not precede its warning"
      end
    end

    test "no event when arguments are not lost" do
      for {name, chunks} <- kept_scenarios() do
        {old, new} = run(chunks)
        {_result, events, log} = new

        assert events == [], "#{name}: unexpected emit"
        assert log == []
        assert old == new, "#{name}: old and new differ"
      end
    end
  end

  describe "telemetry finish reasons" do
    @vocabulary_strings ~w(
      stop length tool_calls tool_use content_filter cancelled incomplete error unknown
      completed end_turn max_tokens max_output_tokens stop_sequence
      model_context_window_exceeded pause_turn refusal content_filtered
      guardrail_intervened malformed_model_output malformed_tool_use
      STOP MAX_TOKENS SAFETY RECITATION BLOCKLIST PROHIBITED_CONTENT SPII LANGUAGE
      IMAGE_SAFETY IMAGE_PROHIBITED_CONTENT IMAGE_RECITATION OTHER
      requires_action requires_continuation budget_exceeded failed in_progress queued
      tool_call function_call
    )

    defp finish_reason_inputs do
      strings =
        Enum.flat_map(@vocabulary_strings, fn string ->
          [string, String.upcase(string), String.downcase(string), String.capitalize(string)]
        end)

      atoms =
        Enum.map(@vocabulary_strings, &String.to_atom/1) ++
          [:stop, :length, :tool_calls, :content_filter, :error, :cancelled, :incomplete] ++
          [:unknown, :tool_use, :end_turn, :max_tokens, :completed, true, false, nil]

      others = [
        "",
        " stop",
        "stop ",
        0,
        1,
        200,
        -1,
        1.0,
        %{},
        %{"finish_reason" => "stop"},
        %{finish_reason: :stop},
        [],
        ["stop"],
        {:stop},
        {"stop", nil},
        <<255>>,
        make_ref()
      ]

      Enum.uniq(strings ++ atoms ++ others)
    end

    test "the stream stop table equals FinishReason.normalize(:telemetry_stream, _)" do
      inputs = finish_reason_inputs()

      mismatches =
        for input <- inputs,
            OldTelemetryFinishReason.stream_finish_reason(input) !==
              FinishReason.normalize(:telemetry_stream, input),
            do: input

      assert mismatches == []
      assert length(inputs) > 150
    end

    test "the response table equals FinishReason.normalize(:telemetry_summary, _)" do
      inputs = finish_reason_inputs()

      mismatches =
        for input <- inputs,
            OldTelemetryFinishReason.normalize_finish_reason(input) !==
              FinishReason.normalize(:telemetry_summary, input),
            do: input

      assert mismatches == []
    end
  end

  describe "Codex retry rule" do
    defp codex_errors do
      statuses = Enum.to_list(100..599) ++ [0, 600, 999, nil, "503", 503.0, :too_many]

      headers = [
        [],
        [{"retry-after", "0"}],
        [{"retry-after", "2"}],
        [{"retry-after", "-5"}],
        [{"retry-after", "Wed, 21 Oct 2015 07:28:00 GMT"}],
        [{"retry-after", "soon"}]
      ]

      responses =
        for status <- statuses, header <- headers do
          %Req.Response{status: status, headers: Map.new(header, fn {k, v} -> {k, [v]} end)}
        end

      transports =
        for reason <- [
              :closed,
              :timeout,
              :econnrefused,
              :nxdomain,
              :pool_not_available,
              nil,
              "closed"
            ],
            do: %Req.TransportError{reason: reason}

      wrapped = [
        %ReqLLM.Error.API.Request{status: 503, reason: "x"},
        %ReqLLM.Error.API.Request{status: 429, reason: "x"},
        %ReqLLM.Error.API.Request{reason: "x", cause: %Req.TransportError{reason: :closed}},
        %Mint.TransportError{reason: :closed},
        %RuntimeError{message: "boom"},
        :timeout,
        {:error, :closed},
        nil,
        %{status: 503}
      ]

      responses ++ transports ++ wrapped
    end

    defp codex_requests do
      retry_counts = [nil, false, 0, 1, 2, 3, 4, 5, 6, 10, 64, 2000, -1, 1.5, "2"]

      for retry_count <- retry_counts, attempt <- 0..6 do
        options = if is_nil(retry_count), do: %{}, else: %{retry_count: retry_count}

        %Req.Request{options: options}
        |> Req.Request.put_private(:req_retry_count, attempt)
      end
    end

    defp observe_retry(fun) do
      fun.()
    rescue
      error -> {:raised, error.__struct__}
    end

    test "OpenAICodex.should_retry?/2 equals the old rule for every input" do
      requests = codex_requests()
      errors = codex_errors()

      results =
        for request <- requests, error <- errors do
          {request.options, error,
           observe_retry(fn -> OldCodexRetry.should_retry?(request, error) end),
           observe_retry(fn -> ReqLLM.Providers.OpenAICodex.should_retry?(request, error) end)}
        end

      assert Enum.reject(results, fn {_, _, old, new} -> old === new end) == []

      outcomes = results |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> Enum.sort()

      assert false in outcomes
      assert {:delay, 1000} in outcomes
      assert {:delay, 8000} in outcomes
      assert {:raised, ArithmeticError} in outcomes
      assert length(requests) * length(errors) > 300_000
    end

    test "a request without options raises only for a retried failure, as before" do
      for error <- [%Req.Response{status: 503}, %Req.Response{status: 404}, :other] do
        assert observe_retry(fn -> OldCodexRetry.should_retry?(%{}, error) end) ===
                 observe_retry(fn -> ReqLLM.Providers.OpenAICodex.should_retry?(%{}, error) end)
      end
    end
  end

  describe "structure" do
    @allowed_emitters ["lib/req_llm/telemetry.ex"]

    test "no telemetry emit outside ReqLLM.Telemetry" do
      found =
        "lib/**/*.ex"
        |> Path.wildcard()
        |> Enum.reject(
          &(&1 in @allowed_emitters or String.starts_with?(&1, "lib/req_llm/telemetry/"))
        )
        |> Enum.filter(fn path ->
          source = File.read!(path)

          String.contains?(source, ":telemetry.execute") or
            String.contains?(source, ":telemetry.span")
        end)

      assert found == []
    end
  end
end

defmodule ReqLLM.Test.AnthropicReduction.OldBuilder do
  @moduledoc """
  The `ReqLLM.Providers.Anthropic.ResponseBuilder` body before roadmap step
  V2-09B, kept as the reference for the reduction equality test.
  """

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder

  def build_response(chunks, metadata, opts) do
    {blocks, chunks} = take_content_blocks(chunks)

    with {:ok, response} <- DefaultBuilder.build_response(chunks, metadata, opts) do
      {:ok,
       response |> ensure_non_empty_content() |> keep_content_blocks(blocks, response.message)}
    end
  end

  @doc false
  @spec build_buffered_response([ReqLLM.StreamChunk.t()], map(), keyword()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def build_buffered_response(chunks, metadata, opts) do
    {blocks, chunks} = take_content_blocks(chunks)

    with {:ok, reduction} <- DefaultBuilder.reduce_output(chunks, metadata, opts, :buffered),
         {:ok, response} <- DefaultBuilder.to_response(reduction, opts) do
      {:ok,
       response
       |> preserve_empty_message(chunks, opts)
       |> keep_content_blocks(blocks, response.message)}
    end
  end

  # Keep wire order for unedited messages that contain signed or redacted thinking.
  defp take_content_blocks(chunks) do
    {meta, rest} =
      Enum.split_with(chunks, fn
        %ReqLLM.StreamChunk{type: :meta, metadata: %{anthropic_content_blocks: _}} -> true
        _chunk -> false
      end)

    case List.last(meta) do
      %ReqLLM.StreamChunk{metadata: %{anthropic_content_blocks: blocks}} -> {blocks, rest}
      nil -> {nil, rest}
    end
  end

  defp keep_content_blocks(%{message: %ReqLLM.Message{} = message} = response, blocks, original)
       when is_list(blocks) do
    metadata =
      (message.metadata || %{})
      |> Map.put(:anthropic_content_blocks, blocks)
      |> Map.put(
        :anthropic_content_snapshot,
        Map.take(message, [:content, :reasoning_details, :tool_calls])
      )

    kept = %{message | metadata: metadata}
    %{response | message: kept, context: replace_message(response.context, original, kept)}
  end

  defp keep_content_blocks(response, _blocks, _original), do: response

  # `Context.merge_response/3` appended the message to the context before it got the blocks.
  defp replace_message(%ReqLLM.Context{} = context, old, new) do
    messages = ReqLLM.Context.to_list(context)

    case List.last(messages) do
      ^old -> %{context | messages: List.replace_at(messages, -1, new)}
      _other -> context
    end
  end

  defp replace_message(context, _old, _new), do: context

  defp ensure_non_empty_content(%{message: %{tool_calls: tc, content: []}} = response)
       when is_list(tc) and tc != [] do
    content = [ContentPart.text("")]
    put_in(response.message.content, content)
  end

  defp ensure_non_empty_content(response), do: response

  defp preserve_empty_message(response, chunks, opts) do
    if Enum.any?(chunks, &message_chunk?/1) do
      response
    else
      %{response | message: nil, context: Keyword.fetch!(opts, :context)}
    end
  end

  defp message_chunk?(%ReqLLM.StreamChunk{type: type})
       when type in [:content, :content_part, :thinking, :tool_call],
       do: true

  defp message_chunk?(_chunk), do: false
end

defmodule ReqLLM.Test.AnthropicReduction.OldDecode do
  @moduledoc """
  The `ReqLLM.Providers.Anthropic.Response.decode_response/2` entry before
  roadmap step V2-09B. The body-to-chunks part moved unchanged into
  `ReqLLM.Providers.Anthropic.Response.buffered_output/2`; the old entry
  handed its result to the old builder.
  """

  alias ReqLLM.Test.AnthropicReduction.OldBuilder

  def decode_response(data, model) when is_map(data) do
    {chunks, metadata} = ReqLLM.Providers.Anthropic.Response.buffered_output(data, model)

    OldBuilder.build_buffered_response(
      chunks,
      metadata,
      context: %ReqLLM.Context{messages: []},
      model: model
    )
  end

  def decode_response(_data, _model) do
    {:error, :not_implemented}
  end
end

defmodule ReqLLM.Provider.AnthropicReductionTest do
  @moduledoc """
  Roadmap V2-09B: the Anthropic Messages family (native Anthropic and the
  Azure, Google Vertex, and Amazon Bedrock Anthropic wrappers) builds every
  `ReqLLM.Response` through `ReqLLM.Provider.Reduction`. Each test compares
  the full response struct of the new path with the builder and the buffered
  decode entry as they were before the step, kept above as reference modules.
  Generated response ids and tool call ids are compared by shape.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.ResponseBuilder, as: Builder
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamServer
  alias ReqLLM.Test.AnthropicReduction.OldBuilder
  alias ReqLLM.Test.AnthropicReduction.OldDecode
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.VCR

  @moduletag :capture_log

  @model LLMDB.Model.new!(%{provider: :anthropic, id: "claude-sonnet-4-5"})
  @context Context.new([Context.user("Hi")])
  @opts [context: @context, model: @model]

  describe "harness scenarios" do
    test "streamed responses equal the reference builder" do
      for scenario <- Fixtures.scenarios(),
          events <- scenario_streams(scenario) do
        assert_stream_same(events, Fixtures.scenario_options(scenario), scenario)
      end
    end

    test "buffered responses equal the reference decode" do
      model = ReqLLM.model!(Fixtures.model(:anthropic))

      for scenario <- Fixtures.scenarios() do
        assert_buffered_same(Fixtures.buffered_body(:anthropic, scenario), model)
      end
    end
  end

  describe "builder edge cases" do
    test "every chunk list and metadata map gives the reference response on both paths" do
      for {name, chunks, metadata} <- edge_cases(),
          fun <- [:build_response, :build_buffered_response] do
        assert_same(
          outcome(fn -> new_path(fun, [chunks, metadata, @opts]) end),
          outcome(fn -> apply(OldBuilder, fun, [chunks, metadata, @opts]) end),
          {fun, name}
        )
      end
    end

    test "missing options, nil metadata, and non-list chunks give the reference outcome" do
      inputs =
        for opts <- [[], [context: @context], [model: @model]] do
          {[StreamChunk.text("Hi")], %{}, opts}
        end ++
          [
            {[StreamChunk.text("Hi")], nil, @opts},
            {[blocks_chunk([%{"type" => "text", "text" => "Hi"}]), StreamChunk.text("Hi")], nil,
             @opts},
            {%{a: 1}, %{}, @opts},
            {:not_a_list, %{}, @opts},
            {[StreamChunk.text("Hi")], %{message_metadata: [:bad]}, @opts},
            {[blocks_chunk([]), StreamChunk.text("Hi")], %{message_metadata: [:bad]}, @opts}
          ]

      for {chunks, metadata, opts} <- inputs,
          fun <- [:build_response, :build_buffered_response] do
        assert_same(
          outcome(fn -> new_path(fun, [chunks, metadata, opts]) end),
          outcome(fn -> apply(OldBuilder, fun, [chunks, metadata, opts]) end),
          {fun, chunks, metadata, opts}
        )
      end
    end

    test "to_response/2 projects a value built outside the builder" do
      for {name, chunks, metadata} <- edge_cases(),
          source <- [:stream, :buffered] do
        reduction =
          [source: source, model: @model, context: @context]
          |> Reduction.new()
          |> Reduction.reduce(chunks)
          |> Reduction.finish(metadata)

        fun = if source == :stream, do: :build_response, else: :build_buffered_response

        assert_same(
          outcome(fn -> Builder.to_response(reduction, []) end),
          outcome(fn -> apply(OldBuilder, fun, [chunks, metadata, @opts]) end),
          {source, name}
        )
      end
    end
  end

  describe "Messages body edge cases" do
    test "every body gives the reference response buffered and streamed" do
      for {name, body} <- bodies() do
        assert_buffered_same(body, @model)
        assert_stream_same(body_events(body), [], name)
      end
    end

    test "a value from from_buffered/3 projects to the reference response" do
      for {name, body} <- bodies() do
        assert {:ok, %Reduction{source: :buffered} = reduction} =
                 Builder.from_buffered(body, @model, context: @context)

        {chunks, metadata} = Anthropic.Response.buffered_output(body, @model)

        assert_same(
          Builder.to_response(reduction, []),
          OldBuilder.build_buffered_response(chunks, metadata, @opts),
          {:from_buffered, name}
        )
      end
    end
  end

  describe "recorded fixtures" do
    test "every Anthropic Messages fixture gives the reference response" do
      counts =
        "test/support/fixtures/**/*.json"
        |> Path.wildcard()
        |> Enum.reduce(%{}, fn path, counts ->
          Map.update(counts, compare_fixture(path), 1, &(&1 + 1))
        end)

      for platform <- [:anthropic, :azure, :google_vertex, :amazon_bedrock] do
        assert Map.get(counts, {platform, :buffered}, 0) > 0, inspect(counts)
      end

      for platform <- [:anthropic, :google_vertex, :amazon_bedrock] do
        assert Map.get(counts, {platform, :stream}, 0) > 0, inspect(counts)
      end

      refute Map.has_key?(counts, :undecodable), inspect(counts)
    end
  end

  defp scenario_streams(:text),
    do: [
      Fixtures.stream_events(:anthropic, :text),
      Fixtures.error_stream_events(:anthropic),
      Fixtures.truncated_stream_events(:anthropic)
    ]

  defp scenario_streams(scenario), do: [Fixtures.stream_events(:anthropic, scenario)]

  defp assert_stream_same(events, scenario_opts, label) do
    {reduction, _response} = ReductionParity.reduce_stream(:anthropic, events, scenario_opts)
    chunks = Reduction.chunks(reduction)
    opts = [context: reduction.context, model: reduction.model]
    expected = outcome(fn -> OldBuilder.build_response(chunks, reduction.metadata, opts) end)

    assert_same(
      outcome(fn -> Builder.build_response(chunks, reduction.metadata, opts) end),
      expected,
      {:build_response, label}
    )

    assert_same(
      outcome(fn -> Builder.to_response(reduction, []) end),
      expected,
      {:to_response, label}
    )
  end

  defp assert_buffered_same(body, model) do
    assert_same(
      outcome(fn -> Anthropic.Response.decode_response(body, model) end),
      outcome(fn -> OldDecode.decode_response(body, model) end),
      {:decode_response, body}
    )
  end

  defp compare_fixture(path) do
    with {:ok, transcript} <- VCR.load(path),
         platform when platform != :other <- platform(transcript) do
      model = fixture_model(transcript)

      if Transcript.streaming?(transcript) do
        compare_stream_fixture(platform, transcript, model, path)
      else
        compare_buffered_fixture(platform, transcript, model)
      end
    else
      _other -> :skipped
    end
  end

  defp compare_buffered_fixture(platform, transcript, model) do
    case VCR.replay_response_body(transcript) do
      body when is_map(body) ->
        assert_buffered_same(body, model)

        assert_buffered_same(
          body,
          LLMDB.Model.new!(%{id: model.provider_model_id || model.id, provider: :anthropic})
        )

        {platform, :buffered}

      _body ->
        :skipped
    end
  end

  defp compare_stream_fixture(platform, transcript, model, path) do
    case outcome(fn -> replay_stream(transcript, model) end) do
      {:raised, _error} ->
        :undecodable

      {chunks, metadata} ->
        opts = [context: @context, model: model]
        expected = outcome(fn -> OldBuilder.build_response(chunks, metadata, opts) end)

        assert_same(
          outcome(fn -> Builder.build_response(chunks, metadata, opts) end),
          expected,
          path
        )

        reduction =
          [source: :stream, model: model, context: @context]
          |> Reduction.new()
          |> Reduction.reduce(chunks)
          |> Reduction.finish(metadata)

        assert_same(
          outcome(fn -> Builder.to_response(reduction, []) end),
          expected,
          {:to_response, path}
        )

        {platform, :stream}
    end
  end

  defp replay_stream(%Transcript{} = transcript, model) do
    {:ok, provider_mod} = ReqLLM.provider(model.provider)
    {:ok, server} = StreamServer.start_link(provider_mod: provider_mod, model: model)

    feeder =
      Task.async(fn ->
        Enum.each(transcript.events, fn
          {:status, code} -> StreamServer.http_event(server, {:status, code})
          {:headers, headers} -> StreamServer.http_event(server, {:headers, headers})
          {:data, binary} -> StreamServer.http_event(server, {:data, binary})
          {:done, :ok} -> StreamServer.http_event(server, :done)
          _event -> :ok
        end)
      end)

    chunks = collect(server, [])
    Task.await(feeder)
    {:ok, metadata} = StreamServer.await_metadata(server, 5_000)
    stop_server(server)
    {chunks, metadata}
  end

  defp stop_server(server) do
    GenServer.stop(server, :normal)
  catch
    :exit, _reason -> :ok
  end

  defp collect(server, acc) do
    case StreamServer.next(server, 5_000) do
      {:ok, chunk} -> collect(server, [chunk | acc])
      :halt -> Enum.reverse(acc)
      {:error, reason} -> raise "stream error: #{inspect(reason)}"
    end
  end

  defp platform(%Transcript{request: request, model_spec: spec}) do
    url = to_string(Map.get(request, "url") || Map.get(request, :url) || "")

    cond do
      String.starts_with?(url, "https://api.anthropic.com/v1/messages") ->
        :anthropic

      String.contains?(url, "services.ai.azure.com/anthropic/v1/messages") ->
        :azure

      String.contains?(url, "/publishers/anthropic/") and String.contains?(url, "awPredict") ->
        :google_vertex

      String.starts_with?(spec, "amazon_bedrock:") and
          String.contains?(url, "/anthropic/v1/messages") ->
        :amazon_bedrock

      String.starts_with?(spec, "amazon_bedrock:") and String.contains?(url, "/invoke") and
          String.contains?(spec, "anthropic") ->
        :amazon_bedrock

      true ->
        :other
    end
  end

  defp fixture_model(%Transcript{model_spec: spec}) do
    case ReqLLM.model(spec) do
      {:ok, model} ->
        model

      _error ->
        [provider, id] = String.split(spec, ":", parts: 2)
        LLMDB.Model.new!(%{provider: String.to_existing_atom(provider), id: id})
    end
  end

  defp new_path(:build_buffered_response, [chunks, metadata, opts]) do
    with {:ok, reduction} <-
           ReqLLM.Provider.Defaults.ResponseBuilder.reduce_output(
             Enum.to_list(chunks),
             metadata,
             opts,
             :buffered
           ) do
      Builder.to_response(reduction, opts)
    end
  end

  defp new_path(fun, args), do: apply(Builder, fun, args)

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  defp assert_same(new, old, label) do
    assert normalize(new) == normalize(old), "#{inspect(label, limit: 5)} differs"
  end

  defp normalize(%Regex{} = regex), do: regex

  defp normalize(%_{} = struct),
    do: struct |> Map.from_struct() |> normalize() |> Map.put(:__struct__, struct.__struct__)

  defp normalize(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {normalize(key), normalize(value)} end)

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)

  defp normalize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> normalize() |> List.to_tuple()

  defp normalize(binary) when is_binary(binary) do
    cond do
      binary =~ ~r/^resp_[0-9a-f]{16}$/ ->
        {:generated, "resp_"}

      binary =~ ~r/^call_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/ ->
        {:generated, "call_"}

      binary =~ ~r/^toolu_[0-9a-f-]{36}$/ ->
        {:generated, "toolu_"}

      true ->
        binary
    end
  end

  defp normalize(value), do: value

  defp blocks_chunk(blocks), do: StreamChunk.meta(%{anthropic_content_blocks: blocks})

  defp tool_start(name, id, index),
    do: StreamChunk.tool_call(name, %{}, %{id: id, index: index, start: true})

  defp fragment(index, text),
    do: StreamChunk.meta(%{tool_call_args: %{index: index, fragment: text}})

  defp edge_cases do
    usage = %{
      input_tokens: 3,
      output_tokens: 2,
      cached_input: 1,
      cache_creation_input_tokens: 4,
      cache_read_input_tokens: 1
    }

    thinking_meta = %{
      signature: "sig_1",
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-thinking-v1",
      provider_data: %{"type" => "thinking"}
    }

    [
      {:empty, [], %{}},
      {:empty_with_blocks, [blocks_chunk([])], %{finish_reason: :stop}},
      {:usage_only, [StreamChunk.meta(%{usage: usage})], %{usage: usage, finish_reason: :stop}},
      {:text, [StreamChunk.text("Hel"), StreamChunk.text("lo")],
       %{finish_reason: :stop, usage: usage, response_id: "msg_1"}},
      {:thinking_signature,
       [
         StreamChunk.thinking("Think", thinking_meta),
         StreamChunk.text("Hello"),
         blocks_chunk([
           %{"type" => "thinking", "thinking" => "Think", "signature" => "sig_1"},
           %{"type" => "text", "text" => "Hello"}
         ])
       ], %{finish_reason: :stop, response_id: "msg_2"}},
      {:redacted_thinking,
       [
         StreamChunk.content_part(
           ContentPart.provider_block(:anthropic, %{"type" => "redacted_thinking", "data" => "x"})
         ),
         StreamChunk.text("Hello"),
         blocks_chunk([%{"type" => "redacted_thinking", "data" => "x"}]),
         blocks_chunk([
           %{"type" => "redacted_thinking", "data" => "x"},
           %{"type" => "text", "text" => "Hello"}
         ])
       ], %{finish_reason: :stop}},
      {:tool_call_only, [tool_start("lookup", "toolu_1", 0), fragment(0, ~s({"q":"a"}))],
       %{finish_reason: :tool_calls}},
      {:tool_call_only_with_blocks,
       [
         tool_start("lookup", "toolu_1", 0),
         fragment(0, ~s({"q":"a"})),
         blocks_chunk([
           %{"type" => "tool_use", "id" => "toolu_1", "name" => "lookup", "input" => %{}}
         ])
       ], %{finish_reason: :tool_calls, response_id: "msg_3"}},
      {:multiple_fragmented_tool_calls,
       [
         StreamChunk.text("Calling"),
         tool_start("lookup", "toolu_1", 1),
         fragment(1, ~s({"q":)),
         tool_start("search", "toolu_2", 2),
         fragment(2, ~s({"term")),
         fragment(1, ~s("x"})),
         fragment(2, ~s(:"y"})),
         StreamChunk.meta(%{finish_reason: :tool_calls, terminal?: true})
       ], %{finish_reason: :tool_calls, usage: usage}},
      {:tool_call_full_arguments,
       [StreamChunk.tool_call("lookup", %{"q" => "z"}, %{id: "toolu_3", index: 0})],
       %{finish_reason: "tool_use"}},
      {:structured_output_tool,
       [
         StreamChunk.tool_call("structured_output", %{"name" => "Ada"}, %{
           id: "toolu_so",
           index: 0
         })
       ], %{finish_reason: :tool_calls, object: %{"name" => "Ada"}}},
      {:json_text, [StreamChunk.text(~s({"name": "Ada"}))], %{finish_reason: :stop}},
      {:server_tool_use,
       [
         StreamChunk.content_part(
           ContentPart.provider_block(:anthropic, %{
             "type" => "server_tool_use",
             "id" => "srvtoolu_1",
             "name" => "web_search",
             "input" => %{"query" => "elixir"}
           })
         ),
         StreamChunk.content_part(
           ContentPart.provider_block(:anthropic, %{
             "type" => "web_search_tool_result",
             "tool_use_id" => "srvtoolu_1",
             "content" => []
           })
         ),
         StreamChunk.thinking("After", thinking_meta),
         StreamChunk.text("Found")
       ], %{finish_reason: :stop}},
      {:stream_only_thinking, [StreamChunk.thinking("hidden", %{stream_only?: true})],
       %{finish_reason: :stop}},
      {:pause_turn, [StreamChunk.text("Searching")], %{finish_reason: :incomplete}},
      {:refusal, [StreamChunk.text("No.")], %{finish_reason: :content_filter}},
      {:string_reason, [StreamChunk.text("x")], %{finish_reason: "end_turn"}},
      {:error_metadata, [StreamChunk.text("Hel")],
       %{error: "overloaded", finish_reason: :error, status: 500, headers: []}},
      {:cancelled, [StreamChunk.text("Hel")], %{finish_reason: :cancelled}},
      {:message_metadata_nil, [StreamChunk.text("Hel"), blocks_chunk([])],
       %{message_metadata: nil, provider_meta: nil, usage: nil}},
      {:message_metadata, [StreamChunk.text("Hel"), blocks_chunk([%{"type" => "text"}])],
       %{message_metadata: %{response_id: "r"}, response_id: "r", response_model: "m"}},
      {:non_chunk_item, [StreamChunk.text("Hel"), %{type: :content, text: "ignored"}],
       %{finish_reason: :stop}}
    ]
  end

  defp bodies do
    usage = %{"input_tokens" => 4, "output_tokens" => 2}

    cache_usage = %{
      "input_tokens" => 10,
      "output_tokens" => 5,
      "cache_creation_input_tokens" => 7,
      "cache_read_input_tokens" => 3,
      "cache_creation" => %{"ephemeral_5m_input_tokens" => 4, "ephemeral_1h_input_tokens" => 3},
      "server_tool_use" => %{"web_search_requests" => 1}
    }

    body = fn content, stop_reason, extra ->
      Map.merge(
        %{
          "id" => "msg_b",
          "type" => "message",
          "role" => "assistant",
          "model" => "claude-sonnet-4-5-20250929",
          "content" => content,
          "stop_reason" => stop_reason,
          "stop_sequence" => nil,
          "usage" => usage
        },
        extra
      )
    end

    text = fn value -> %{"type" => "text", "text" => value} end
    thinking = %{"type" => "thinking", "thinking" => "Think", "signature" => "sig_1"}

    tool = fn id, name, input ->
      %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
    end

    server_tool = %{
      "type" => "server_tool_use",
      "id" => "srvtoolu_1",
      "name" => "web_search",
      "input" => %{"query" => "elixir"}
    }

    search_result = %{
      "type" => "web_search_tool_result",
      "tool_use_id" => "srvtoolu_1",
      "content" => [
        %{
          "type" => "web_search_result",
          "url" => "https://elixir-lang.org",
          "title" => "Elixir",
          "encrypted_content" => "enc"
        }
      ]
    }

    cited =
      Map.put(text.("Elixir is functional."), "citations", [
        %{
          "type" => "web_search_result_location",
          "url" => "https://elixir-lang.org",
          "title" => "Elixir",
          "cited_text" => "functional"
        }
      ])

    [
      {:text, body.([text.("Hello")], "end_turn", %{})},
      {:cache_usage, body.([text.("Hello")], "end_turn", %{"usage" => cache_usage})},
      {:thinking, body.([thinking, text.("Hello")], "end_turn", %{})},
      {:redacted_thinking,
       body.(
         [%{"type" => "redacted_thinking", "data" => "opaque"}, thinking, text.("Hi")],
         "end_turn",
         %{}
       )},
      {:multiple_tool_calls,
       body.(
         [
           text.("Calling"),
           tool.("toolu_1", "lookup", %{"q" => "a"}),
           tool.("toolu_2", "search", %{"term" => "b", "n" => [1, 2]})
         ],
         "tool_use",
         %{}
       )},
      {:tool_call_only, body.([tool.("toolu_3", "lookup", %{})], "tool_use", %{})},
      {:empty_content, body.([], "end_turn", %{})},
      {:empty_text, body.([text.("")], "end_turn", %{})},
      {:no_content, Map.delete(body.([], "end_turn", %{}), "content")},
      {:no_id_or_model, body.([text.("x")], "end_turn", %{}) |> Map.drop(["id", "model"])},
      {:web_search,
       body.(
         [thinking, server_tool, search_result, thinking, cited, text.(" More.")],
         "end_turn",
         %{"usage" => cache_usage}
       )},
      {:pause_turn, body.([server_tool], "pause_turn", %{})},
      {:refusal, body.([text.("I can't help.")], "refusal", %{})},
      {:max_tokens, body.([text.("Partial")], "max_tokens", %{})},
      {:stop_sequence, body.([text.("Done")], "stop_sequence", %{"stop_sequence" => "END"})},
      {:context_window, body.([text.("x")], "model_context_window_exceeded", %{})},
      {:unknown_stop, body.([text.("x")], "something_new", %{})},
      {:nil_stop, body.([text.("x")], nil, %{})},
      {:structured_output_tool,
       body.([tool.("toolu_so", "structured_output", %{"name" => "Ada"})], "tool_use", %{})},
      {:json_schema_text, body.([text.(~s({"name":"Ada"}))], "end_turn", %{})},
      {:container, body.([text.("x")], "end_turn", %{"container" => %{"id" => "c_1"}})}
    ]
  end

  defp body_events(body) do
    usage = body["usage"] || %{}

    message =
      body
      |> Map.take(["id", "type", "role", "model"])
      |> Map.merge(%{
        "content" => [],
        "stop_reason" => nil,
        "usage" => Map.put(usage, "output_tokens", 1)
      })

    blocks =
      body
      |> Map.get("content", [])
      |> Enum.with_index()
      |> Enum.flat_map(fn {block, index} -> block_events(block, index) end)

    [{"message_start", %{"message" => message}}] ++
      blocks ++
      [
        {"message_delta",
         %{
           "delta" => %{"stop_reason" => body["stop_reason"], "stop_sequence" => nil},
           "usage" => %{"output_tokens" => usage["output_tokens"] || 0}
         }},
        {"message_stop", %{}}
      ]
  end

  defp block_events(%{"type" => "text", "text" => text} = block, index) do
    citations =
      Enum.map(
        block["citations"] || [],
        &delta(index, %{"type" => "citations_delta", "citation" => &1})
      )

    [start(index, %{"type" => "text", "text" => ""})] ++
      Enum.map(halves(text), &delta(index, %{"type" => "text_delta", "text" => &1})) ++
      citations ++ [stop(index)]
  end

  defp block_events(%{"type" => "thinking"} = block, index) do
    [start(index, %{"type" => "thinking", "thinking" => ""})] ++
      Enum.map(
        halves(block["thinking"]),
        &delta(index, %{"type" => "thinking_delta", "thinking" => &1})
      ) ++
      [
        delta(index, %{"type" => "signature_delta", "signature" => block["signature"]}),
        stop(index)
      ]
  end

  defp block_events(%{"type" => type, "input" => input} = block, index)
       when type in ["tool_use", "server_tool_use"] do
    [start(index, Map.put(block, "input", %{}))] ++
      Enum.map(
        halves(Jason.encode!(input)),
        &delta(index, %{"type" => "input_json_delta", "partial_json" => &1})
      ) ++ [stop(index)]
  end

  defp block_events(block, index), do: [start(index, block), stop(index)]

  defp start(index, block),
    do: {"content_block_start", %{"index" => index, "content_block" => block}}

  defp delta(index, delta), do: {"content_block_delta", %{"index" => index, "delta" => delta}}
  defp stop(index), do: {"content_block_stop", %{"index" => index}}

  defp halves(""), do: []

  defp halves(text) do
    {first, second} = String.split_at(text, div(String.length(text), 2))
    Enum.reject([first, second], &(&1 == ""))
  end
end

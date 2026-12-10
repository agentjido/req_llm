defmodule ReqLLM.Test.OpenAIReduction.OldDefaultBuilder do
  @moduledoc """
  The `ReqLLM.Provider.Defaults.ResponseBuilder` body before roadmap step
  V2-09A, kept as the reference for the reduction equality test.
  """

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  @spec build_response([StreamChunk.t()], map(), keyword()) ::
          {:ok, Response.t()} | {:error, term()}
  def build_response(chunks, metadata, opts) do
    do_build_response(chunks, metadata, opts, :stream)
  end

  @doc false
  @spec build_buffered_response([StreamChunk.t()], map(), keyword()) ::
          {:ok, Response.t()} | {:error, term()}
  def build_buffered_response(chunks, metadata, opts) do
    do_build_response(chunks, metadata, opts, :buffered)
  end

  defp do_build_response(chunks, metadata, opts, profile) do
    context = Keyword.fetch!(opts, :context)
    model = Keyword.fetch!(opts, :model)

    acc =
      chunks
      |> accumulator_chunks(profile)
      |> then(&ChunkAccumulator.reduce(ChunkAccumulator.new(), &1))

    reconstructed_tool_calls = ChunkAccumulator.finalize_tool_calls_for_response(acc)
    normalized_tool_calls = normalize_tool_calls(reconstructed_tool_calls, profile)

    text_content = ChunkAccumulator.finalize_text(acc)
    thinking_content = ChunkAccumulator.finalize_thinking(acc)

    content_parts =
      materialize_content_parts(
        profile,
        chunks,
        acc,
        text_content,
        thinking_content,
        normalized_tool_calls
      )

    reasoning_details = materialize_reasoning_details(profile, chunks, acc, model.provider)

    message = %Message{
      role: :assistant,
      content: content_parts,
      tool_calls: if(normalized_tool_calls != [], do: normalized_tool_calls),
      metadata: materialize_message_metadata(profile, metadata),
      reasoning_details: reasoning_details
    }

    object = materialize_object(profile, message, metadata)
    usage = normalize_usage_fields(metadata[:usage])
    finish_reason = normalize_finish_reason(metadata[:finish_reason])
    base_provider_meta = metadata[:provider_meta] || %{}

    provider_meta =
      base_provider_meta
      |> put_streamed_logprobs(ChunkAccumulator.finalize_logprobs(acc))
      |> put_streamed_annotations(ChunkAccumulator.finalize_annotations(acc))

    base_response = %Response{
      id: materialize_response_id(profile, metadata),
      model: materialize_model(profile, metadata, model),
      context: context,
      message: message,
      object: object,
      stream?: false,
      stream: nil,
      usage: usage,
      finish_reason: finish_reason,
      provider_meta: provider_meta,
      error: nil
    }

    merged_response = Context.merge_response(context, base_response)

    {:ok, merged_response}
  rescue
    error -> {:error, error}
  end

  defp put_streamed_logprobs(provider_meta, []), do: provider_meta

  defp put_streamed_logprobs(provider_meta, tokens),
    do: Map.put(provider_meta, :logprobs, tokens)

  defp put_streamed_annotations(provider_meta, []), do: provider_meta

  defp put_streamed_annotations(provider_meta, annotations) do
    if Map.has_key?(provider_meta, "annotations") or Map.has_key?(provider_meta, :annotations) do
      provider_meta
    else
      Map.put(provider_meta, "annotations", annotations)
    end
  end

  # ============================================================================
  # Tool Call Normalization
  # ============================================================================

  @doc """
  Normalize tool calls to `ToolCall` structs.

  Accepts various input formats:
  - `ToolCall` structs (passed through)
  - Maps with atom keys `%{id:, name:, arguments:}`
  - Maps with string keys `%{"id" =>, "name" =>, "arguments" =>}`

  Arguments can be maps (encoded to JSON) or JSON strings (passed through).
  """
  @spec normalize_tool_calls([map() | ToolCall.t()]) :: [ToolCall.t()]
  def normalize_tool_calls(tool_calls) when is_list(tool_calls) do
    normalize_tool_calls(tool_calls, :stream)
  end

  def normalize_tool_calls(_), do: []

  defp normalize_tool_calls(tool_calls, profile) when is_list(tool_calls) do
    Enum.map(tool_calls, &normalize_tool_call(&1, profile))
  end

  defp normalize_tool_calls(_tool_calls, _profile), do: []

  defp normalize_tool_call(%ToolCall{} = call, _profile), do: call

  defp normalize_tool_call(%{id: id, name: name, arguments: args} = m, profile) do
    constructor =
      if ToolCall.flagged_builtin?(m), do: &ToolCall.new_builtin/3, else: &ToolCall.new/3

    constructor.(id, name, encode_tool_args(args))
    |> put_tool_call_metadata(m, profile)
  end

  defp normalize_tool_call(%{"id" => id, "name" => name, "arguments" => args} = m, profile) do
    constructor =
      if ToolCall.flagged_builtin?(m), do: &ToolCall.new_builtin/3, else: &ToolCall.new/3

    constructor.(id, name, encode_tool_args(args))
    |> put_tool_call_metadata(m, profile)
  end

  defp normalize_tool_call(other, profile) when is_map(other) do
    constructor =
      if ToolCall.flagged_builtin?(other), do: &ToolCall.new_builtin/3, else: &ToolCall.new/3

    constructor.(other[:id], other[:name], encode_tool_args(other[:arguments]))
    |> put_tool_call_metadata(other, profile)
  end

  # Buffered responses keep only the markers the caller acts on: the
  # async flag, the provider status of a builtin call (so a failed
  # `web_search_call` reaches the OTel tool span as an error), and the flag
  # for arguments that were not a JSON object (normalized to `{}`).
  defp put_tool_call_metadata(%ToolCall{} = call, source, :buffered) do
    ToolCall.put_metadata(
      call,
      Map.take(ToolCall.metadata(source), [
        :async,
        "async",
        :invalid_arguments,
        "invalid_arguments",
        :status,
        "status",
        :agent,
        "agent",
        :namespace,
        "namespace"
      ])
    )
  end

  defp put_tool_call_metadata(%ToolCall{} = call, source, _profile) do
    ToolCall.put_metadata(call, ToolCall.metadata(source))
  end

  defp encode_tool_args(args) when is_binary(args), do: args
  defp encode_tool_args(nil), do: Jason.encode!(%{})
  defp encode_tool_args(args), do: Jason.encode!(args)

  # ============================================================================
  # Content Building
  # ============================================================================

  @doc """
  Build content parts from text, thinking, and tool calls.

  Keep the original text and thinking content, including JSON text.
  Structured values are extracted separately into `Response.object`.
  """
  @spec build_content_parts(String.t(), String.t(), [ToolCall.t()]) :: [ContentPart.t()]
  def build_content_parts(text_content, thinking_content, _tool_calls) do
    []
    |> maybe_add_text_part(text_content)
    |> maybe_add_thinking_part(thinking_content)
  end

  defp maybe_add_text_part(parts, ""), do: parts

  defp maybe_add_text_part(parts, text) do
    parts ++ [%ContentPart{type: :text, text: text}]
  end

  defp maybe_add_thinking_part(parts, ""), do: parts

  defp maybe_add_thinking_part(parts, thinking) do
    parts ++ [%ContentPart{type: :thinking, text: thinking}]
  end

  # ============================================================================
  # Object Extraction
  # ============================================================================

  defp extract_object_from_message(%Message{content: content, tool_calls: tool_calls}) do
    with nil <- extract_from_tool_calls(tool_calls),
         nil <- extract_from_content(content) do
      extract_from_text(content, tool_calls)
    end
  end

  defp extract_from_tool_calls(tool_calls) when is_list(tool_calls) do
    Enum.find_value(tool_calls, &extract_structured_output_args/1)
  end

  defp extract_from_tool_calls(_), do: nil

  defp extract_structured_output_args(%ToolCall{} = tc) do
    if ToolCall.matches_name?(tc, "structured_output") do
      ToolCall.args_map(tc)
    end
  end

  defp extract_structured_output_args(%{name: "structured_output", arguments: args})
       when is_map(args) do
    args
  end

  defp extract_structured_output_args(_), do: nil

  defp extract_from_content(content) when is_list(content) do
    Enum.find_value(content, fn
      %{type: :object, object: obj} when is_map(obj) -> obj
      _ -> nil
    end)
  end

  defp extract_from_text(content, tool_calls) when tool_calls in [nil, []] do
    text =
      content
      |> Enum.filter(&(&1.type == :text))
      |> Enum.map_join("", & &1.text)

    if looks_like_json?(text) do
      case Jason.decode(text) do
        {:ok, object} when is_map(object) -> object
        _ -> nil
      end
    end
  end

  defp extract_from_text(_content, _tool_calls), do: nil

  defp looks_like_json?(text) do
    trimmed = String.trim(text)
    String.starts_with?(trimmed, "{") and String.ends_with?(trimmed, "}")
  end

  defp accumulator_chunks(chunks, :buffered) do
    Enum.map(chunks, &restore_buffered_tool_arguments/1)
  end

  defp accumulator_chunks(chunks, _profile), do: chunks

  defp restore_buffered_tool_arguments(
         %StreamChunk{
           type: :tool_call,
           metadata: %{buffered_arguments: arguments} = metadata
         } = chunk
       )
       when is_binary(arguments) do
    %{chunk | arguments: arguments, metadata: Map.delete(metadata, :buffered_arguments)}
  end

  defp restore_buffered_tool_arguments(
         %StreamChunk{
           type: :tool_call,
           metadata: %{unparseable_arguments: true, raw_arguments: raw_arguments} = metadata
         } = chunk
       )
       when is_binary(raw_arguments) do
    %{chunk | arguments: raw_arguments, metadata: drop_buffered_argument_metadata(metadata)}
  end

  defp restore_buffered_tool_arguments(
         %StreamChunk{type: :tool_call, metadata: %{invalid_arguments: true} = metadata} = chunk
       ) do
    %{chunk | metadata: drop_buffered_argument_metadata(metadata)}
  end

  defp restore_buffered_tool_arguments(chunk), do: chunk

  defp drop_buffered_argument_metadata(metadata) do
    Map.drop(metadata, [
      :decoded_arguments,
      :raw_arguments,
      :unparseable_arguments
    ])
  end

  defp materialize_content_parts(:buffered, chunks, _acc, _text, _thinking, _tool_calls) do
    Enum.flat_map(chunks, fn
      %StreamChunk{type: :content, text: text} -> [%ContentPart{type: :text, text: text}]
      %StreamChunk{type: :thinking, text: text} -> [%ContentPart{type: :thinking, text: text}]
      %StreamChunk{type: :content_part, metadata: %{stream_only?: true}} -> []
      %StreamChunk{type: :content_part, content_part: %ContentPart{} = part} -> [part]
      _chunk -> []
    end)
  end

  defp materialize_content_parts(_profile, _chunks, acc, text, thinking, tool_calls) do
    if ChunkAccumulator.ordered_content?(acc) do
      ChunkAccumulator.finalize_ordered_content(acc)
    else
      build_content_parts(text, thinking, tool_calls)
    end
  end

  defp materialize_reasoning_details(:buffered, _chunks, acc, _provider) do
    case ChunkAccumulator.finalize_reasoning_details(acc) do
      [] -> nil
      details -> details
    end
  end

  defp materialize_reasoning_details(_profile, chunks, acc, provider) do
    case ChunkAccumulator.finalize_reasoning_details(acc) do
      [] -> extract_reasoning_from_thinking_chunks(chunks, provider)
      details -> details
    end
  end

  defp materialize_message_metadata(:buffered, metadata) do
    Map.get(metadata, :message_metadata, %{})
  end

  defp materialize_message_metadata(_profile, metadata), do: build_message_metadata(metadata)

  defp materialize_object(:buffered, _message, metadata), do: Map.get(metadata, :object)
  defp materialize_object(_profile, message, _metadata), do: extract_object_from_message(message)

  defp materialize_model(:buffered, metadata, model) do
    case Map.fetch(metadata, :response_model) do
      {:ok, response_model} -> response_model
      :error -> model.id
    end
  end

  defp materialize_model(_profile, _metadata, model), do: model.id

  defp materialize_response_id(:buffered, metadata) do
    case Map.fetch(metadata, :response_id) do
      {:ok, response_id} -> response_id
      :error -> generate_response_id()
    end
  end

  defp materialize_response_id(_profile, metadata) do
    metadata[:response_id] || generate_response_id()
  end

  # ============================================================================
  # Metadata Helpers
  # ============================================================================

  defp build_message_metadata(metadata) do
    base = %{}

    base =
      if metadata[:response_id] do
        Map.put(base, :response_id, metadata[:response_id])
      else
        base
      end

    base =
      if metadata[:phase] do
        Map.put(base, :phase, metadata[:phase])
      else
        base
      end

    if metadata[:phase_items] do
      Map.put(base, :phase_items, metadata[:phase_items])
    else
      base
    end
  end

  defp generate_response_id do
    "resp_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
  end

  defp normalize_usage_fields(nil), do: nil

  defp normalize_usage_fields(usage) when is_map(usage) do
    usage
    |> Map.put_new(:cached_tokens, Map.get(usage, :cached_input, 0))
    |> Map.put_new(:reasoning_tokens, Map.get(usage, :reasoning, 0))
  end

  # Normalize finish_reason to atoms (providers may emit strings)
  # Uses explicit mapping to avoid atom table exhaustion from untrusted input
  defp normalize_finish_reason(nil), do: nil
  defp normalize_finish_reason(reason) when is_atom(reason), do: reason
  defp normalize_finish_reason("stop"), do: :stop
  defp normalize_finish_reason("completed"), do: :stop
  defp normalize_finish_reason("tool_calls"), do: :tool_calls
  defp normalize_finish_reason("length"), do: :length
  defp normalize_finish_reason("max_tokens"), do: :length
  defp normalize_finish_reason("max_output_tokens"), do: :length
  defp normalize_finish_reason("content_filter"), do: :content_filter
  defp normalize_finish_reason("tool_use"), do: :tool_calls
  defp normalize_finish_reason("end_turn"), do: :stop
  defp normalize_finish_reason("error"), do: :error
  defp normalize_finish_reason("cancelled"), do: :cancelled
  defp normalize_finish_reason("incomplete"), do: :incomplete
  # Fallback to :unknown for any unrecognized values to prevent atom table exhaustion
  defp normalize_finish_reason(_other), do: :unknown

  defp extract_reasoning_from_thinking_chunks(chunks, provider) do
    thinking_chunks =
      Enum.filter(chunks, fn
        %StreamChunk{type: :thinking, metadata: %{stream_only?: true}} -> false
        %StreamChunk{type: :thinking} -> true
        _ -> false
      end)

    case thinking_chunks do
      [] ->
        nil

      chunks_list ->
        chunks_list
        |> Enum.with_index()
        |> Enum.map(fn {chunk, index} ->
          meta = chunk.metadata

          %Message.ReasoningDetails{
            text: chunk.text,
            signature: meta[:signature],
            encrypted?: meta[:encrypted?] || false,
            provider: meta[:provider] || provider,
            format: meta[:format] || "openai-reasoning-content-v1",
            index: index,
            provider_data: meta[:provider_data]
          }
        end)
    end
  end
end

defmodule ReqLLM.Test.OpenAIReduction.OldResponsesBuilder do
  @moduledoc """
  The `ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder` body before
  roadmap step V2-09A, kept as the reference for the reduction equality test.
  """

  alias ReqLLM.StreamChunk
  alias ReqLLM.Test.OpenAIReduction.OldDefaultBuilder, as: DefaultBuilder
  alias ReqLLM.ToolCall

  @summary_part_separator "\n\n"

  def build_response(chunks, metadata, opts) do
    with {:ok, response} <-
           DefaultBuilder.build_response(
             render_summary_boundaries(
               ReqLLM.Providers.OpenAI.MultiAgent.rendered_chunks(chunks)
             ),
             normalize_metadata(chunks, metadata),
             opts
           ) do
      {:ok, preserve_compaction_replay(response, chunks, metadata, opts)}
    end
  end

  defp render_summary_boundaries(chunks) do
    {rendered, _last_part} =
      Enum.map_reduce(chunks, nil, fn
        %StreamChunk{type: :thinking, text: text, metadata: %{summary_index: index} = meta} =
            chunk,
        last_part
        when is_integer(index) and is_binary(text) and text != "" ->
          part = {meta[:item_id], meta[:output_index], index}

          rendered =
            if last_part != nil and last_part != part do
              separator =
                ReqLLM.Message.ContentPart.thinking(@summary_part_separator)
                |> StreamChunk.content_part()

              [separator, chunk]
            else
              [chunk]
            end

          {rendered, part}

        chunk, last_part ->
          {[chunk], last_part}
      end)

    List.flatten(rendered)
  end

  @doc false
  @spec build_buffered_response([StreamChunk.t()], map(), keyword()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def build_buffered_response(chunks, metadata, opts) do
    DefaultBuilder.build_buffered_response(chunks, metadata, opts)
  end

  defp preserve_compaction_replay(response, chunks, metadata, opts) do
    replay =
      metadata[:responses_replay] ||
        Enum.find_value(Enum.reverse(chunks), & &1.metadata[:responses_replay])

    if replay do
      message = %{
        response.message
        | metadata: Map.put(response.message.metadata, :responses_replay, replay)
      }

      ReqLLM.Context.merge_response(Keyword.fetch!(opts, :context), %{response | message: message})
    else
      response
    end
  end

  defp normalize_metadata(chunks, metadata) do
    has_actionable_tool_calls? = Enum.any?(chunks, &actionable_tool_call_chunk?/1)

    if has_actionable_tool_calls? and finish_reason_is_stop?(metadata[:finish_reason]) do
      Map.put(metadata, :finish_reason, :tool_calls)
    else
      metadata
    end
  end

  defp finish_reason_is_stop?(:stop), do: true
  defp finish_reason_is_stop?("stop"), do: true
  defp finish_reason_is_stop?(_), do: false

  defp actionable_tool_call_chunk?(%StreamChunk{type: :tool_call, metadata: meta}) do
    not ToolCall.flagged_builtin?(meta)
  end

  defp actionable_tool_call_chunk?(_), do: false
end

defmodule ReqLLM.Provider.OpenAIReductionTest do
  @moduledoc """
  Roadmap V2-09A: the OpenAI Chat Completions family (through
  `ReqLLM.Provider.Defaults.ResponseBuilder`) and the OpenAI Responses family
  (through `ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder`) build
  every `ReqLLM.Response` through `ReqLLM.Provider.Reduction`. Each test
  compares the full response struct of the new path with the builders as
  they were before the step, kept above as reference modules. Generated
  response ids and tool call ids are compared by shape.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.OpenAIDecoder
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.OpenAI.ResponsesAPI
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder, as: ResponsesBuilder
  alias ReqLLM.StreamChunk
  alias ReqLLM.Test.OpenAIReduction.OldDefaultBuilder
  alias ReqLLM.Test.OpenAIReduction.OldResponsesBuilder
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.VCR
  alias ReqLLM.ToolCall

  @moduletag :capture_log

  @model LLMDB.Model.new!(%{provider: :openai, id: "gpt-4o"})
  @context Context.new([Context.user("Hi")])
  @opts [context: @context, model: @model]

  @builders [
    {DefaultBuilder, OldDefaultBuilder},
    {ResponsesBuilder, OldResponsesBuilder}
  ]

  describe "harness scenarios" do
    for family <- [:openai_chat, :openai_responses] do
      @family family

      test "#{family} streamed responses equal the reference builder" do
        builder = builder(@family)

        for scenario <- Fixtures.scenarios(),
            events <- scenario_streams(@family, scenario) do
          {reduction, _response} =
            ReductionParity.reduce_stream(@family, events, Fixtures.scenario_options(scenario))

          chunks = Reduction.chunks(reduction)
          opts = [context: reduction.context, model: reduction.model]

          assert_same(
            builder.build_response(chunks, reduction.metadata, opts),
            reference(builder).build_response(chunks, reduction.metadata, opts),
            {@family, scenario}
          )

          assert_same(
            builder.to_response(reduction, []),
            reference(builder).build_response(chunks, reduction.metadata, opts),
            {@family, scenario, :to_response}
          )
        end
      end

      test "#{family} buffered responses equal the reference builder" do
        model = ReqLLM.model!(Fixtures.model(@family))

        for scenario <- Fixtures.scenarios() do
          assert_buffered_same(@family, Fixtures.buffered_body(@family, scenario), model)
        end
      end
    end
  end

  describe "builder edge cases" do
    test "every chunk list and metadata map gives the reference response on both paths" do
      for {name, chunks, metadata} <- edge_cases(),
          {builder, old} <- @builders,
          fun <- [:build_response, :build_buffered_response] do
        assert_same(
          outcome(fn -> new_path(builder, fun, [chunks, metadata, @opts]) end),
          outcome(fn -> apply(old, fun, [chunks, metadata, @opts]) end),
          {builder, fun, name}
        )
      end
    end

    test "missing options return the reference error" do
      for {builder, old} <- @builders,
          fun <- [:build_response, :build_buffered_response],
          opts <- [[], [context: @context], [model: @model]] do
        assert_same(
          new_path(builder, fun, [[StreamChunk.text("Hi")], %{}, opts]),
          apply(old, fun, [[StreamChunk.text("Hi")], %{}, opts]),
          {builder, fun, opts}
        )
      end
    end

    test "to_response/2 projects a value built outside the builders" do
      for {name, chunks, metadata} <- edge_cases(),
          {builder, old} <- @builders,
          source <- [:stream, :buffered] do
        reduction =
          [source: source, model: @model, context: @context]
          |> Reduction.new()
          |> Reduction.reduce(chunks)
          |> Reduction.finish(metadata)

        fun = if source == :stream, do: :build_response, else: :build_buffered_response

        assert_same(
          outcome(fn -> builder.to_response(reduction, []) end),
          outcome(fn -> apply(old, fun, [chunks, metadata, @opts]) end),
          {builder, source, name}
        )
      end
    end
  end

  describe "buffered body edge cases" do
    test "OpenAI Chat bodies give the reference response" do
      for body <- chat_bodies() do
        assert_buffered_same(:openai_chat, body, @model)
      end
    end

    test "OpenAI Responses bodies give the reference response" do
      for body <- responses_bodies(), operation <- [:chat, :object] do
        assert_buffered_same(:openai_responses, body, @model, operation)
      end
    end
  end

  describe "recorded fixtures" do
    test "every replayable OpenAI-family fixture gives the reference response" do
      counts =
        "test/support/fixtures/**/*.json"
        |> Path.wildcard()
        |> Enum.reduce(%{}, fn path, counts ->
          kind = compare_fixture(path)
          Map.update(counts, kind, 1, &(&1 + 1))
        end)

      assert Map.get(counts, {:chat, :buffered}, 0) > 0
      assert Map.get(counts, {:chat, :stream}, 0) > 0
      assert Map.get(counts, {:responses, :buffered}, 0) > 0
      assert Map.get(counts, {:responses, :stream}, 0) > 0
      assert Map.get(counts, :undecodable, 0) <= 1
    end
  end

  defp builder(:openai_chat), do: DefaultBuilder
  defp builder(:openai_responses), do: ResponsesBuilder

  defp reference(DefaultBuilder), do: OldDefaultBuilder
  defp reference(ResponsesBuilder), do: OldResponsesBuilder

  defp scenario_streams(family, :text),
    do: [
      Fixtures.stream_events(family, :text),
      Fixtures.error_stream_events(family),
      Fixtures.truncated_stream_events(family)
    ]

  defp scenario_streams(family, scenario), do: [Fixtures.stream_events(family, scenario)]

  defp assert_buffered_same(family, body, model, operation \\ :chat)

  defp assert_buffered_same(:openai_chat, body, model, _operation) do
    assert_same(
      outcome(fn -> OpenAIDecoder.decode_response_body_openai_format(body, model) end),
      outcome(fn ->
        {chunks, metadata} = OpenAIDecoder.buffered_output(body, model)

        OldDefaultBuilder.build_buffered_response(chunks, metadata,
          context: %Context{messages: []},
          model: model
        )
      end),
      {:chat_body, body}
    )
  end

  defp assert_buffered_same(:openai_responses, body, model, operation) do
    req = %Req.Request{
      options: %{context: @context, operation: operation, compiled_schema: nil},
      private: %{req_llm_model: model}
    }

    new =
      outcome(fn ->
        case ResponsesAPI.decode_response({req, %Req.Response{status: 200, body: body}}) do
          {_req, %Req.Response{body: response}} -> {:ok, response}
          {_req, error} -> {:error, error}
        end
      end)

    assert_same(
      new,
      outcome(fn ->
        {chunks, metadata} = ResponsesAPI.buffered_output(body, model, req)

        OldResponsesBuilder.build_buffered_response(chunks, metadata,
          context: @context,
          model: model
        )
      end),
      {:responses_body, operation, body}
    )
  end

  defp compare_fixture(path) do
    with {:ok, transcript} <- VCR.load(path),
         kind when kind != :other <- protocol(transcript) do
      model = fixture_model(transcript)

      if Transcript.streaming?(transcript) do
        compare_stream_fixture(kind, transcript, model, path)
      else
        compare_buffered_fixture(kind, transcript, model)
      end
    else
      _other -> :skipped
    end
  end

  defp compare_buffered_fixture(kind, transcript, model) do
    case VCR.replay_response_body(transcript) do
      body when is_map(body) and kind == :chat ->
        assert_buffered_same(:openai_chat, body, model)
        {:chat, :buffered}

      body when is_map(body) ->
        assert_buffered_same(:openai_responses, body, model)
        {:responses, :buffered}

      _body ->
        :skipped
    end
  end

  defp compare_stream_fixture(kind, transcript, model, path) do
    case outcome(fn -> stream_chunks(kind, transcript, model) end) do
      {:raised, _error} -> :undecodable
      chunks -> compare_stream_chunks(kind, chunks, model, path)
    end
  end

  defp stream_chunks(kind, transcript, model) do
    transcript
    |> Transcript.joined_data()
    |> ReqLLM.Streaming.SSE.parse_sse_binary()
    |> Enum.flat_map(&decode_event(kind, &1, model))
  end

  defp compare_stream_chunks(kind, chunks, model, path) do
    metadata = stream_metadata(chunks)
    builder = if kind == :chat, do: DefaultBuilder, else: ResponsesBuilder
    opts = [context: @context, model: model]
    expected = outcome(fn -> reference(builder).build_response(chunks, metadata, opts) end)

    assert_same(outcome(fn -> builder.build_response(chunks, metadata, opts) end), expected, path)

    reduction =
      [source: :stream, model: model, context: @context]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    assert_same(
      outcome(fn -> builder.to_response(reduction, []) end),
      expected,
      {:to_response, path}
    )

    {kind, :stream}
  end

  defp decode_event(:chat, event, model),
    do: ReqLLM.Provider.Defaults.default_decode_stream_event(event, model)

  defp decode_event(:responses, event, model), do: ResponsesAPI.decode_stream_event(event, model)

  defp stream_metadata(chunks) do
    Enum.reduce(chunks, %{}, fn
      %StreamChunk{type: :meta, metadata: metadata}, acc ->
        Map.merge(
          acc,
          Map.take(metadata, [
            :usage,
            :finish_reason,
            :response_id,
            :phase,
            :phase_items,
            :responses_replay,
            :provider_meta
          ])
        )

      _chunk, acc ->
        acc
    end)
  end

  defp protocol(%Transcript{request: request}) do
    url = to_string(Map.get(request, "url") || Map.get(request, :url) || "")

    cond do
      String.contains?(url, "/chat/completions") -> :chat
      String.ends_with?(url, "/responses") -> :responses
      true -> :other
    end
  end

  defp fixture_model(%Transcript{model_spec: spec}) do
    case ReqLLM.model(spec) do
      {:ok, model} ->
        model

      _error ->
        LLMDB.Model.new!(%{provider: :openai, id: spec |> String.split(":") |> List.last()})
    end
  end

  defp new_path(builder, :build_buffered_response, [chunks, metadata, opts]) do
    with {:ok, reduction} <- DefaultBuilder.reduce_output(chunks, metadata, opts, :buffered) do
      builder.to_response(reduction, opts)
    end
  end

  defp new_path(builder, fun, args), do: apply(builder, fun, args)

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

      true ->
        binary
    end
  end

  defp normalize(value), do: value

  defp tool_start(name, id, index, extra \\ %{}),
    do: StreamChunk.tool_call(name, %{}, Map.merge(%{id: id, index: index, start: true}, extra))

  defp fragment(index, text),
    do: StreamChunk.meta(%{tool_call_args: %{index: index, fragment: text}})

  defp edge_cases do
    usage = %{input_tokens: 3, output_tokens: 2, cached_input: 1, reasoning: 1}

    [
      {:empty, [], %{}},
      {:empty_text, [StreamChunk.text("")], %{finish_reason: :stop}},
      {:text, [StreamChunk.text("Hel"), StreamChunk.text("lo")],
       %{finish_reason: "stop", usage: usage, response_id: "chatcmpl_1"}},
      {:thinking_then_text, [StreamChunk.thinking("Think"), StreamChunk.text("Hello")],
       %{finish_reason: "completed", response_model: "gpt-4o-2024", phase: "final_answer"}},
      {:thinking_signature,
       [
         StreamChunk.thinking("A", %{signature: "sig", encrypted?: true, provider: :openrouter}),
         StreamChunk.thinking("hidden", %{stream_only?: true}),
         StreamChunk.thinking("B", %{format: "x-v1", provider_data: %{"k" => 1}})
       ], %{finish_reason: "length"}},
      {:multiple_fragmented_tool_calls,
       [
         StreamChunk.text("Calling"),
         tool_start("lookup", "call_1", 0),
         tool_start("search", "call_2", 1),
         fragment(0, ~s({"q":)),
         fragment(1, ~s({"term")),
         fragment(0, ~s("x"})),
         fragment(1, ~s(:"y"})),
         StreamChunk.meta(%{finish_reason: :tool_calls, terminal?: true})
       ], %{finish_reason: "tool_calls", usage: usage}},
      {:tool_call_with_full_arguments,
       [StreamChunk.tool_call("lookup", %{"q" => "z"}, %{id: "call_3", index: 0})],
       %{finish_reason: :stop}},
      {:tool_call_without_id, [StreamChunk.tool_call("lookup", %{"q" => "z"}, %{index: 0})],
       %{finish_reason: "stop"}},
      {:builtin_tool_call,
       [
         StreamChunk.tool_call(
           "web_search",
           %{},
           ToolCall.put_builtin_flag(%{id: "ws_1", index: 0, status: "failed", extra: 1}, true)
         ),
         StreamChunk.text("Done")
       ], %{finish_reason: "stop"}},
      {:buffered_arguments,
       [
         StreamChunk.tool_call("lookup", %{}, %{
           id: "call_4",
           index: 0,
           buffered_arguments: ~s({"q":"b"}),
           async: true,
           agent: "a",
           other: "dropped"
         })
       ], %{finish_reason: "tool_calls", response_id: nil, response_model: nil}},
      {:unparseable_arguments,
       [
         StreamChunk.tool_call("lookup", %{}, %{
           id: "call_5",
           index: 0,
           invalid_arguments: true,
           unparseable_arguments: true,
           raw_arguments: "{not json",
           decoded_arguments: %{}
         })
       ], %{finish_reason: "tool_calls"}},
      {:invalid_arguments,
       [
         StreamChunk.tool_call("lookup", %{}, %{
           id: "call_6",
           index: 0,
           invalid_arguments: true,
           raw_arguments: "[1]",
           decoded_arguments: %{}
         })
       ], %{finish_reason: "tool_calls"}},
      {:seeded_raw_arguments,
       [tool_start("lookup", "call_7", 0, %{raw_arguments: "{"}), fragment(0, ~s("q":1}))],
       %{finish_reason: "tool_calls"}},
      {:structured_output_tool,
       [
         StreamChunk.tool_call("structured_output", %{"name" => "Ada"}, %{id: "so_1", index: 0})
       ], %{finish_reason: "stop", object: %{"name" => "Ada"}}},
      {:json_text, [StreamChunk.text(~s( {"name": "Ada"} ))],
       %{finish_reason: "stop", object: %{"name" => "Ada"}}},
      {:invalid_json_text, [StreamChunk.text("{not json}")], %{finish_reason: "stop"}},
      {:object_content_part,
       [StreamChunk.content_part(%ContentPart{type: :text, text: "x"}), StreamChunk.text("y")],
       %{finish_reason: "stop"}},
      {:phased_content_parts,
       [
         StreamChunk.content_part(ContentPart.text("Plan", %{phase: "commentary"})),
         StreamChunk.content_part(%ContentPart{type: :text, text: "s"}, %{stream_only?: true}),
         StreamChunk.text("Answer", %{phase: "final_answer", output_index: 1})
       ], %{finish_reason: "stop", phase_items: [%{"phase" => "commentary"}]}},
      {:summary_parts,
       [
         StreamChunk.thinking("A", %{summary_index: 0, item_id: "rs_1", output_index: 0}),
         StreamChunk.thinking("B", %{summary_index: 1, item_id: "rs_1", output_index: 0}),
         StreamChunk.thinking("", %{summary_index: 2, item_id: "rs_1", output_index: 0}),
         StreamChunk.text("Hello")
       ], %{finish_reason: "completed"}},
      {:responses_replay,
       [
         StreamChunk.text("Hi", %{responses_replay: [%{"type" => "compaction"}]}),
         StreamChunk.meta(%{responses_replay: [%{"type" => "compaction", "id" => "c_1"}]})
       ], %{finish_reason: "completed"}},
      {:responses_replay_metadata, [StreamChunk.text("Hi")],
       %{finish_reason: "completed", responses_replay: [%{"type" => "compaction"}]}},
      {:usage_only_final_chunk,
       [
         StreamChunk.text("Hello"),
         StreamChunk.meta(%{finish_reason: "stop"}),
         StreamChunk.meta(%{usage: usage, terminal?: true})
       ], %{usage: usage}},
      {:logprobs_and_annotations,
       [
         StreamChunk.text("Hello"),
         StreamChunk.meta(%{logprobs: [%{"token" => "Hel"}]}),
         StreamChunk.meta(%{logprobs: [%{"token" => "lo"}]}),
         StreamChunk.meta(%{annotations: [%{"type" => "url_citation", "url" => "u"}]})
       ], %{finish_reason: "stop"}},
      {:annotations_already_present,
       [StreamChunk.text("Hi"), StreamChunk.meta(%{annotations: [%{"type" => "a"}]})],
       %{provider_meta: %{"annotations" => [], :logprobs => [1]}}},
      {:reasoning_details,
       [
         StreamChunk.thinking("Think"),
         StreamChunk.meta(%{
           reasoning_details: [
             %ReqLLM.Message.ReasoningDetails{text: "Think", index: 0, provider: :openrouter}
           ]
         })
       ], %{finish_reason: "stop"}},
      {:refusal, [StreamChunk.text("I can't help with that.")],
       %{finish_reason: "content_filter", provider_meta: %{"refusals" => ["no"]}}},
      {:error_metadata, [StreamChunk.text("Hel")],
       %{error: "overloaded", finish_reason: :error, status: 500, headers: []}},
      {:incomplete, [StreamChunk.text("Hel")], %{finish_reason: "incomplete"}},
      {:cancelled, [StreamChunk.text("Hel")], %{finish_reason: :cancelled}},
      {:unknown_finish_reason, [StreamChunk.text("Hel")], %{finish_reason: "other"}},
      {:message_metadata_nil, [StreamChunk.text("Hel")],
       %{message_metadata: nil, provider_meta: nil, usage: nil}},
      {:message_metadata, [StreamChunk.text("Hel")],
       %{message_metadata: %{response_id: "r"}, response_id: "r", response_model: "m"}},
      {:non_chunk_item, [StreamChunk.text("Hel"), %{type: :content, text: "ignored"}],
       %{finish_reason: "stop"}}
    ]
  end

  defp chat_bodies do
    [
      %{},
      %{"id" => "c1", "choices" => []},
      %{
        "id" => "c2",
        "model" => "gpt-4o-2024",
        "object" => "chat.completion",
        "system_fingerprint" => "fp",
        "choices" => [
          %{
            "finish_reason" => "tool_calls",
            "logprobs" => %{"content" => [%{"token" => "a", "logprob" => -0.1}]},
            "message" => %{
              "role" => "assistant",
              "content" => "Calling",
              "reasoning_content" => "Think",
              "annotations" => [
                %{"type" => "url_citation", "url_citation" => %{"url" => "u", "title" => "t"}}
              ],
              "reasoning_details" => [
                %{"type" => "reasoning.encrypted", "data" => "enc", "format" => "f", "index" => 0}
              ],
              "tool_calls" => [
                %{
                  "id" => "call_a",
                  "type" => "function",
                  "function" => %{"name" => "lookup", "arguments" => ~s({"q":"a"})}
                },
                %{
                  "id" => "call_b",
                  "type" => "function",
                  "function" => %{"name" => "search", "arguments" => "{bad json"}
                },
                %{
                  "id" => "call_c",
                  "type" => "function",
                  "function" => %{"name" => "list", "arguments" => "[1, 2]"}
                }
              ]
            }
          }
        ],
        "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 7, "total_tokens" => 12}
      },
      %{
        "id" => "c3",
        "choices" => [
          %{
            "finish_reason" => "stop",
            "message" => %{
              "role" => "assistant",
              "content" => [
                %{"type" => "text", "text" => ~s({"name":"Ada"})},
                %{"type" => "thinking", "thinking" => "T"}
              ],
              "refusal" => nil
            }
          }
        ]
      },
      %{
        "id" => "c4",
        "choices" => [
          %{
            "finish_reason" => "content_filter",
            "message" => %{"role" => "assistant", "content" => nil, "refusal" => "No."}
          }
        ]
      },
      %{
        "id" => "c5",
        "choices" => [%{"finish_reason" => "length", "delta" => %{"content" => "partial"}}]
      },
      %{
        "id" => "c6",
        "choices" => [
          %{
            "finish_reason" => "stop",
            "message" => %{
              "role" => "assistant",
              "content" => "",
              "reasoning" => "R",
              "tool_calls" => [
                %{
                  "id" => "so",
                  "type" => "function",
                  "function" => %{"name" => "structured_output", "arguments" => ~s({"a":1})}
                }
              ]
            }
          }
        ]
      }
    ]
  end

  defp responses_bodies do
    message = fn text, extra ->
      Map.merge(
        %{
          "type" => "message",
          "id" => "msg_1",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
        },
        extra
      )
    end

    reasoning = %{
      "type" => "reasoning",
      "id" => "rs_1",
      "summary" => [
        %{"type" => "summary_text", "text" => "One"},
        %{"type" => "summary_text", "text" => "Two"}
      ],
      "encrypted_content" => "enc"
    }

    call = fn id, name, args ->
      %{
        "type" => "function_call",
        "id" => "fc_" <> id,
        "call_id" => "call_" <> id,
        "name" => name,
        "arguments" => args,
        "status" => "completed"
      }
    end

    usage = %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}

    [
      %{"id" => "r0", "status" => "completed", "output" => []},
      %{
        "id" => "r1",
        "model" => "gpt-4o-2024",
        "status" => "completed",
        "usage" => usage,
        "output" => [reasoning, message.(~s({"name":"Ada"}), %{})]
      },
      %{
        "id" => "r2",
        "status" => "completed",
        "output" => [
          call.("1", "lookup", ~s({"q":"a"})),
          call.("2", "search", "{bad"),
          call.("3", "structured_output", ~s({"name":"Ada"}))
        ]
      },
      %{
        "id" => "r3",
        "status" => "completed",
        "output" => [
          %{
            "type" => "message",
            "id" => "msg_r",
            "role" => "assistant",
            "content" => [%{"type" => "refusal", "refusal" => "No."}]
          }
        ]
      },
      %{
        "id" => "r4",
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "max_output_tokens"},
        "output" => [message.("Part", %{})]
      },
      %{
        "id" => "r5",
        "status" => "completed",
        "output" => [
          message.("Plan", %{"phase" => "commentary", "id" => "m1"}),
          message.("Answer", %{"phase" => "final_answer", "id" => "m2"}),
          %{"type" => "web_search_call", "id" => "ws_1", "status" => "failed"}
        ]
      },
      %{
        "id" => "r6",
        "status" => "completed",
        "output" => [
          message.("Before", %{"id" => "m1"}),
          %{"type" => "compaction", "id" => "cmp_1", "encrypted_content" => "x"},
          reasoning,
          message.("After", %{"id" => "m2"})
        ]
      },
      %{
        "id" => "r7",
        "status" => "completed",
        "output_text" => "Direct",
        "output" => [
          message.("Cited", %{
            "content" => [
              %{
                "type" => "output_text",
                "text" => "Cited",
                "annotations" => [%{"type" => "url_citation", "url" => "u"}]
              }
            ]
          }),
          %{"type" => "code_interpreter_call", "id" => "ci_1", "code" => "1+1", "outputs" => []}
        ]
      }
    ]
  end
end

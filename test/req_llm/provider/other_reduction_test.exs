defmodule ReqLLM.Test.OtherReduction.OldMinimaxBuilder do
  @moduledoc false

  alias ReqLLM.Message
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder

  def build_response(chunks, metadata, opts) do
    with {:ok, response} <- DefaultBuilder.build_response(chunks, metadata, opts) do
      {:ok, assemble_response_reasoning_details(response)}
    end
  end

  defp assemble_response_reasoning_details(%{message: %{reasoning_details: details}} = response)
       when is_list(details) do
    assembled_details = assemble_reasoning_details(details)
    message = %{response.message | reasoning_details: assembled_details}
    context = update_context_message(response.context, response.message, assembled_details)
    %{response | message: message, context: context}
  end

  defp assemble_response_reasoning_details(response), do: response

  defp update_context_message(%ReqLLM.Context{} = context, message, details) do
    messages = ReqLLM.Context.to_list(context)

    case messages do
      [] ->
        context

      _ ->
        {init, [last]} = Enum.split(messages, -1)

        if is_struct(last, Message) and last.role == message.role do
          %{context | messages: init ++ [%{last | reasoning_details: details}]}
        else
          context
        end
    end
  end

  defp update_context_message(context, _message, _details), do: context

  defp assemble_reasoning_details(details) do
    details
    |> Enum.reduce(%{keys: [], details: %{}}, &accumulate_reasoning_detail/2)
    |> then(fn acc -> Enum.map(acc.keys, &Map.fetch!(acc.details, &1)) end)
  end

  defp accumulate_reasoning_detail(%Message.ReasoningDetails{provider: :minimax} = detail, acc) do
    key = reasoning_detail_key(detail)

    if Map.has_key?(acc.details, key) do
      details = Map.update!(acc.details, key, &merge_reasoning_details(&1, detail))
      %{acc | details: details}
    else
      %{acc | keys: acc.keys ++ [key], details: Map.put(acc.details, key, detail)}
    end
  end

  defp accumulate_reasoning_detail(detail, acc) do
    key = {:passthrough, length(acc.keys)}
    %{acc | keys: acc.keys ++ [key], details: Map.put(acc.details, key, detail)}
  end

  defp merge_reasoning_details(left, right) do
    %{
      left
      | text: join_text(left.text, right.text),
        signature: left.signature || right.signature,
        encrypted?: left.encrypted? || right.encrypted?,
        provider_data: Map.merge(left.provider_data || %{}, right.provider_data || %{})
    }
  end

  defp reasoning_detail_key(%Message.ReasoningDetails{signature: signature})
       when is_binary(signature) and signature != "" do
    {:signature, signature}
  end

  defp reasoning_detail_key(%Message.ReasoningDetails{} = detail) do
    {:index, detail.index, detail.format}
  end

  defp join_text(left, right) when is_binary(left) and is_binary(right), do: left <> right
  defp join_text(nil, right), do: right
  defp join_text(left, nil), do: left
  defp join_text(left, right), do: "#{left}#{right}"
end

defmodule ReqLLM.Test.OtherReduction.OldReflectionBuilder do
  @moduledoc false

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder

  def build_response(chunks, metadata, opts) do
    with {:ok, response} <- DefaultBuilder.build_response(chunks, metadata, opts) do
      if Enum.any?(response.message.content, &match?(%{type: :object}, &1)) do
        acc = ChunkAccumulator.reduce(ChunkAccumulator.new(), chunks)
        text = ChunkAccumulator.finalize_text(acc)
        thinking = ChunkAccumulator.finalize_thinking(acc)
        content = [ContentPart.text(text)]

        content =
          if thinking == "", do: content, else: content ++ [ContentPart.thinking(thinking)]

        message = %{response.message | content: content}

        response =
          ReqLLM.Context.merge_response(Keyword.fetch!(opts, :context), %{
            response
            | message: message
          })

        {:ok, response}
      else
        {:ok, response}
      end
    end
  end
end

defmodule ReqLLM.Test.OtherReduction.OldXAIBuilder do
  @moduledoc false

  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Providers.XAI.Watermark

  def build_response(chunks, metadata, opts) do
    provider_meta =
      metadata
      |> Map.get(:provider_meta, %{})
      |> Watermark.put_provider_metadata(Map.get(metadata, :headers, []))

    DefaultBuilder.build_response(chunks, Map.put(metadata, :provider_meta, provider_meta), opts)
  end
end

defmodule ReqLLM.Test.OtherReduction.OldConverse do
  @moduledoc false

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.ToolCall

  @reasoning_format "bedrock-converse-v1"

  def parse_response(response_body, opts) do
    message_data = get_in(response_body, ["output", "message"])
    stop_reason = response_body["stopReason"]
    usage = response_body["usage"]

    message = parse_message(message_data)

    initial_response = %ReqLLM.Response{
      id: get_in(response_body, ["output", "messageId"]) || "unknown",
      model: opts[:model] || "bedrock-converse",
      context: %ReqLLM.Context{messages: []},
      message: message,
      finish_reason: map_stop_reason(stop_reason),
      usage: parse_usage(usage),
      provider_meta:
        response_body |> response_provider_meta() |> put_annotations(citations(message_data)),
      stream?: false
    }

    original_context = opts[:context] || %ReqLLM.Context{messages: []}
    merge_opts = [tools: opts[:tools]]
    response = ReqLLM.Context.merge_response(original_context, initial_response, merge_opts)

    final_response =
      cond do
        json_schema_output?(opts) -> AdapterHelpers.extract_object_from_text(response, opts)
        opts[:operation] == :object -> extract_and_set_object(response, opts)
        true -> response
      end

    {:ok, final_response}
  end

  defp extract_and_set_object(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  defp json_schema_output?(opts) do
    opts[:operation] == :object and
      AdapterHelpers.structured_output_mode(opts) == :json_schema
  end

  defp reasoning_detail(%{redacted: data}, index) when is_binary(data) do
    %ReasoningDetails{
      encrypted?: true,
      provider: :amazon_bedrock,
      format: @reasoning_format,
      index: index,
      provider_data: %{"redactedContent" => data}
    }
  end

  defp reasoning_detail(%{text: text, signature: signature}, index) do
    %ReasoningDetails{
      text: text,
      signature: signature,
      encrypted?: signature != nil,
      provider: :amazon_bedrock,
      format: @reasoning_format,
      index: index
    }
  end

  defp response_provider_meta(response_body) do
    provider_meta(response_body["trace"], get_in(response_body, ["usage", "cacheDetails"]))
  end

  defp provider_meta(trace, cache_details) do
    %{}
    |> maybe_put_meta(:trace, trace)
    |> maybe_put_meta(:cache_details, cache_details)
  end

  defp maybe_put_meta(meta, _key, nil), do: meta
  defp maybe_put_meta(meta, key, value), do: Map.put(meta, key, value)

  defp citations(%{"content" => blocks}) when is_list(blocks) do
    {annotations, _offset} =
      Enum.map_reduce(blocks, 0, fn block, offset ->
        case block do
          %{"citationsContent" => cited} ->
            stop = offset + text_length(citation_text(cited))
            {citation_ranges(Map.get(cited, "citations", []), offset, stop), stop}

          %{"text" => text} ->
            {[], offset + text_length(text)}

          _ ->
            {[], offset}
        end
      end)

    annotations |> List.flatten() |> Enum.uniq()
  end

  defp citations(_message_data), do: []

  defp citation_ranges(citations, start, stop) do
    Enum.map(citations, &Map.merge(&1, %{"start_index" => start, "end_index" => stop}))
  end

  defp text_length(text), do: text |> String.to_charlist() |> length()

  defp citation_text(block), do: Enum.map_join(Map.get(block, "content", []), & &1["text"])

  defp put_annotations(provider_meta, []), do: provider_meta

  defp put_annotations(provider_meta, citations),
    do: Map.put(provider_meta, "annotations", citations)

  defp parse_message(nil), do: nil

  defp parse_message(message_data) do
    role = parse_role(message_data["role"])
    content_blocks = message_data["content"] || []

    {tool_calls, content_parts} = parse_content_with_tool_calls(content_blocks)

    message = %Message{
      role: role,
      content: content_parts,
      reasoning_details: parse_reasoning_details(content_blocks)
    }

    if tool_calls == [] do
      message
    else
      %{message | tool_calls: tool_calls}
    end
  end

  defp parse_reasoning_details(content_blocks) do
    content_blocks
    |> Enum.flat_map(fn
      %{"reasoningContent" => %{"reasoningText" => %{"text" => text} = reasoning}} ->
        [%{text: text, signature: reasoning["signature"], redacted: nil}]

      %{"reasoningContent" => %{"redactedContent" => data}} ->
        [%{text: nil, signature: nil, redacted: data}]

      _ ->
        []
    end)
    |> Enum.with_index(&reasoning_detail/2)
    |> case do
      [] -> nil
      details -> details
    end
  end

  defp parse_role("user"), do: :user
  defp parse_role("assistant"), do: :assistant
  defp parse_role("system"), do: :system
  defp parse_role("tool"), do: :tool
  defp parse_role(_), do: :assistant

  defp parse_content_with_tool_calls(content_blocks) when is_list(content_blocks) do
    Enum.reduce(content_blocks, {[], []}, fn block, {tool_calls, content_parts} ->
      case block do
        %{"toolUse" => tool_use} ->
          tool_call =
            ToolCall.new(
              tool_use["toolUseId"],
              tool_use["name"],
              Jason.encode!(tool_use["input"])
            )

          {[tool_call | tool_calls], content_parts}

        _ ->
          if part = parse_content_block(block) do
            {tool_calls, [part | content_parts]}
          else
            {tool_calls, content_parts}
          end
      end
    end)
    |> then(fn {tool_calls, content_parts} ->
      deduplicated_tool_calls =
        tool_calls
        |> Enum.reverse()
        |> Enum.uniq_by(fn tool_call ->
          {tool_call.function.name, tool_call.function.arguments}
        end)

      duplicates_removed = length(tool_calls) - length(deduplicated_tool_calls)

      if duplicates_removed > 0 do
        require Logger

        Logger.warning(
          "[ReqLLM] Removed #{duplicates_removed} duplicate tool call(s). " <>
            "This is a known issue with Meta Llama models on AWS Bedrock. " <>
            "See: https://github.com/meta-llama/llama-models/issues/229"
        )
      end

      {deduplicated_tool_calls, Enum.reverse(content_parts)}
    end)
  end

  defp parse_content_with_tool_calls(_), do: {[], []}

  defp parse_content_block(%{"text" => text}) do
    cleaned_text = strip_malformed_tool_json(text)

    if cleaned_text != "" do
      ContentPart.text(cleaned_text)
    end
  end

  defp parse_content_block(%{"reasoningContent" => %{"reasoningText" => %{"text" => text}}}) do
    ContentPart.thinking(text)
  end

  defp parse_content_block(%{"reasoningContent" => _redacted}), do: nil

  defp parse_content_block(%{"citationsContent" => block}) do
    case citation_text(block) do
      "" -> nil
      text -> ContentPart.text(text)
    end
  end

  defp parse_content_block(%{"image" => _image}) do
    nil
  end

  defp parse_content_block(_), do: nil

  defp strip_malformed_tool_json(text) when is_binary(text) do
    trimmed = String.trim(text)

    case trimmed do
      "{\"name\":" <> rest ->
        if String.contains?(rest, "null") and String.contains?(rest, "}") do
          require Logger

          Logger.warning(
            "[ReqLLM] Stripped malformed tool JSON from response: #{inspect(trimmed)}. " <>
              "This is a known issue with Meta Llama models outputting null JSON when confused about tool usage. " <>
              "See: https://github.com/ggml-org/llama.cpp/issues/14697"
          )

          ""
        else
          text
        end

      _ ->
        text
    end
  end

  defp strip_malformed_tool_json(text), do: text

  defp parse_usage(nil), do: nil

  defp parse_usage(usage) do
    input = usage["inputTokens"] || 0
    output = usage["outputTokens"] || 0
    cache_read = usage["cacheReadInputTokens"] || 0
    cache_write = usage["cacheWriteInputTokens"] || 0

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: input + output,
      cache_read_tokens: cache_read,
      cache_write_tokens: cache_write,
      cached_tokens: cache_read,
      cache_creation_tokens: cache_write,
      reasoning_tokens: 0,
      input_includes_cached: false
    }
  end

  defp map_stop_reason("end_turn"), do: :stop
  defp map_stop_reason("tool_use"), do: :tool_calls
  defp map_stop_reason("max_tokens"), do: :length
  defp map_stop_reason("model_context_window_exceeded"), do: :length
  defp map_stop_reason("stop_sequence"), do: :stop
  defp map_stop_reason("content_filtered"), do: :content_filter
  defp map_stop_reason("guardrail_intervened"), do: :content_filter
  defp map_stop_reason("malformed_model_output"), do: :error
  defp map_stop_reason("malformed_tool_use"), do: :error
  defp map_stop_reason(_), do: :unknown
end

defmodule ReqLLM.Provider.OtherReductionTest do
  @moduledoc """
  Roadmap V2-09D: the MiniMax, Reflection, and xAI builders and the Bedrock
  Converse family build their `ReqLLM.Response` values through
  `ReqLLM.Provider.Reduction`. Each test compares the full response struct of
  the new path with the code as it was before the step, kept above as
  reference modules. Generated response ids and tool call ids are compared by
  shape.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.OpenAIDecoder
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.AmazonBedrock.Converse
  alias ReqLLM.Providers.AmazonBedrock.Converse.ResponseBuilder, as: ConverseBuilder
  alias ReqLLM.Providers.Minimax.ResponseBuilder, as: MinimaxBuilder
  alias ReqLLM.Providers.Reflection.ResponseBuilder, as: ReflectionBuilder
  alias ReqLLM.Providers.XAI.ResponseBuilder, as: XAIBuilder
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamServer
  alias ReqLLM.Test.OtherReduction.OldConverse
  alias ReqLLM.Test.OtherReduction.OldMinimaxBuilder
  alias ReqLLM.Test.OtherReduction.OldReflectionBuilder
  alias ReqLLM.Test.OtherReduction.OldXAIBuilder
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.VCR

  @moduletag :capture_log

  @context Context.new([Context.user("Hi")])

  @builders [
    {MinimaxBuilder, OldMinimaxBuilder,
     LLMDB.Model.new!(%{provider: :minimax, id: "MiniMax-M2"})},
    {ReflectionBuilder, OldReflectionBuilder,
     LLMDB.Model.new!(%{provider: :reflection, id: "Beam-1.0-501B-A23B"})},
    {XAIBuilder, OldXAIBuilder, LLMDB.Model.new!(%{provider: :xai, id: "grok-4"})}
  ]

  @fixture_providers %{
    "xai" => {ReqLLM.Providers.XAI, XAIBuilder, OldXAIBuilder},
    "minimax" => {ReqLLM.Providers.Minimax, MinimaxBuilder, OldMinimaxBuilder},
    "reflection" => {ReqLLM.Providers.Reflection, ReflectionBuilder, OldReflectionBuilder}
  }

  describe "wrapper builders on the harness scenarios" do
    test "streamed OpenAI-compatible scenarios give the reference response" do
      for {builder, old, _model} <- @builders,
          scenario <- Fixtures.scenarios(),
          events <- scenario_streams(:openai_chat, scenario) do
        {reduction, _response} =
          ReductionParity.reduce_stream(:openai_chat, events, Fixtures.scenario_options(scenario))

        assert_stream_same(builder, old, reduction, {builder, scenario})
      end
    end

    test "buffered OpenAI-compatible scenarios give the default decoder response" do
      for {builder, _old, model} <- @builders, scenario <- Fixtures.scenarios() do
        assert_wrapper_buffered_same(
          builder,
          Fixtures.buffered_body(:openai_chat, scenario),
          model
        )
      end
    end
  end

  describe "wrapper builder edge cases" do
    test "every chunk list and metadata map gives the reference response" do
      for {builder, old, model} <- @builders,
          {name, chunks, metadata} <- wrapper_edge_cases(model) do
        opts = [context: @context, model: model]

        assert_same(
          outcome(fn -> builder.build_response(chunks, metadata, opts) end),
          outcome(fn -> old.build_response(chunks, metadata, opts) end),
          {builder, name}
        )

        if is_map(metadata) do
          reduction =
            [source: :stream, model: model, context: @context]
            |> Reduction.new()
            |> Reduction.reduce(chunks)
            |> Reduction.finish(metadata)

          assert_same(
            outcome(fn -> builder.to_response(reduction, []) end),
            outcome(fn -> old.build_response(chunks, metadata, opts) end),
            {builder, :to_response, name}
          )
        end
      end
    end

    test "missing options return the reference result" do
      for {builder, old, model} <- @builders,
          opts <- [[], [context: @context], [model: model]] do
        assert_same(
          outcome(fn -> builder.build_response([StreamChunk.text("Hi")], %{}, opts) end),
          outcome(fn -> old.build_response([StreamChunk.text("Hi")], %{}, opts) end),
          {builder, opts}
        )
      end
    end

    test "a buffered value projects through the default builder" do
      for {builder, _old, model} <- @builders,
          {name, chunks, metadata} <- wrapper_edge_cases(model),
          is_map(metadata) do
        reduction =
          [source: :buffered, model: model, context: @context]
          |> Reduction.new()
          |> Reduction.reduce(chunks)
          |> Reduction.finish(metadata)

        assert_same(
          outcome(fn -> builder.to_response(reduction, []) end),
          outcome(fn -> DefaultBuilder.to_response(reduction, []) end),
          {builder, :buffered, name}
        )
      end
    end

    test "the xAI buffered decode gives the default decoder response" do
      model = LLMDB.Model.new!(%{provider: :xai, id: "grok-4"})

      for body <- xai_bodies() do
        req = %Req.Request{options: %{model: "grok-4", operation: :chat, context: @context}}
        resp = %Req.Response{status: 200, body: body, headers: %{"x-watermark" => ["true"]}}

        {_req, %Req.Response{body: decoded}} = ReqLLM.Providers.XAI.decode_response({req, resp})
        {:ok, expected} = OpenAIDecoder.decode_response_body_openai_format(body, model)

        expected =
          Context.merge_response(@context, %{
            expected
            | provider_meta: Map.put(expected.provider_meta, :watermarked, true)
          })

        assert_same(decoded, expected, {:xai_body, body})
        assert_wrapper_buffered_same(XAIBuilder, body, model)
      end
    end
  end

  describe "Bedrock Converse on the harness scenarios" do
    test "streamed scenarios give the default builder response" do
      for scenario <- Fixtures.scenarios(),
          events <- scenario_streams(:bedrock_converse, scenario) do
        {reduction, _response} =
          ReductionParity.reduce_stream(
            :bedrock_converse,
            events,
            Fixtures.scenario_options(scenario)
          )

        chunks = Reduction.chunks(reduction)
        opts = [context: reduction.context, model: reduction.model]

        assert ReqLLM.Provider.ResponseBuilder.for_model(reduction.model) == DefaultBuilder

        assert_same(
          ConverseBuilder.to_response(reduction, []),
          DefaultBuilder.build_response(chunks, reduction.metadata, opts),
          {:bedrock_converse, scenario}
        )
      end
    end

    test "buffered scenarios give the reference response" do
      for scenario <- Fixtures.scenarios() do
        assert_converse_same(Fixtures.buffered_body(:bedrock_converse, scenario))
      end
    end
  end

  describe "Bedrock Converse body edge cases" do
    test "every body gives the reference response with every option form" do
      for body <- converse_bodies() do
        assert_converse_same(body)
      end
    end

    test "the reduction value carries the decoded body" do
      body = Enum.at(converse_bodies(), 1)

      {:ok, reduction} =
        ConverseBuilder.from_buffered(body, "converse-model", model: "converse-model")

      assert reduction.source == :buffered
      assert reduction.finish_reason.raw == "end_turn"
      assert reduction.finish_reason.carried == :stop
      assert reduction.terminal == :complete
      assert reduction.usage_source == :buffered
      assert reduction.response_id == "msg_2"
      assert reduction.response_model == "converse-model"

      assert Enum.map(Reduction.chunks(reduction), & &1.type) ==
               [:thinking, :content, :tool_call, :meta, :meta]
    end
  end

  describe "recorded fixtures" do
    test "every replayable fixture of the migrated families gives the reference response" do
      counts =
        ~w(xai minimax reflection amazon_bedrock)
        |> Enum.flat_map(&Path.wildcard("test/support/fixtures/#{&1}/**/*.json"))
        |> Enum.reduce(%{}, fn path, counts ->
          Map.update(counts, compare_fixture(path), 1, &(&1 + 1))
        end)

      for kind <- [
            {"xai", :buffered},
            {"xai", :stream},
            {"minimax", :buffered},
            {"minimax", :stream},
            {"reflection", :buffered},
            {"reflection", :stream},
            {:converse, :buffered},
            {:converse, :stream}
          ] do
        assert Map.get(counts, kind, 0) > 0, "no #{inspect(kind)} fixtures"
      end

      assert Map.get(counts, :undecodable, 0) == 0
    end
  end

  defp scenario_streams(family, :text),
    do: [
      Fixtures.stream_events(family, :text),
      Fixtures.error_stream_events(family),
      Fixtures.truncated_stream_events(family)
    ]

  defp scenario_streams(family, scenario), do: [Fixtures.stream_events(family, scenario)]

  defp assert_stream_same(builder, old, %Reduction{} = reduction, label) do
    chunks = Reduction.chunks(reduction)
    opts = [context: reduction.context, model: reduction.model]
    expected = outcome(fn -> old.build_response(chunks, reduction.metadata, opts) end)

    assert_same(
      outcome(fn -> builder.build_response(chunks, reduction.metadata, opts) end),
      expected,
      label
    )

    assert_same(outcome(fn -> builder.to_response(reduction, []) end), expected, {:to, label})
  end

  defp assert_wrapper_buffered_same(builder, body, model) do
    assert_same(
      outcome(fn ->
        with {:ok, reduction} <- builder.from_buffered(body, model, []) do
          builder.to_response(reduction, [])
        end
      end),
      outcome(fn -> OpenAIDecoder.decode_response_body_openai_format(body, model) end),
      {builder, :buffered_body, body}
    )
  end

  defp assert_converse_same(body) do
    for opts <- converse_options() do
      assert_same(
        outcome(fn -> Converse.parse_response(body, opts) end),
        outcome(fn -> OldConverse.parse_response(body, opts) end),
        {:converse_body, opts, body}
      )
    end
  end

  defp converse_options do
    tools = [Fixtures.lookup_tool()]

    [
      [],
      [model: "converse-model", context: @context],
      [model: "converse-model", context: @context, tools: tools],
      %{model: "converse-model", context: @context, operation: :chat, tools: tools},
      [model: "converse-model", context: @context, operation: :object],
      %{model: "converse-model", context: @context, operation: :object},
      [
        model: "converse-model",
        context: @context,
        operation: :object,
        provider_options: [anthropic_structured_output_mode: :json_schema]
      ],
      %{
        model: "converse-model",
        context: @context,
        operation: :object,
        anthropic_structured_output_mode: :json_schema
      }
    ]
  end

  defp compare_fixture(path) do
    [provider | _rest] = path |> Path.relative_to("test/support/fixtures") |> Path.split()

    with {:ok, transcript} <- VCR.load(path),
         kind when kind != :other <- protocol(provider, transcript) do
      model = fixture_model(provider, transcript)

      if Transcript.streaming?(transcript) do
        compare_stream_fixture(kind, transcript, model)
      else
        compare_buffered_fixture(kind, transcript, model)
      end
    else
      _other -> :skipped
    end
  end

  defp compare_buffered_fixture(kind, transcript, model) do
    case VCR.replay_response_body(transcript) do
      body when is_map(body) and kind == :converse ->
        assert_converse_same(body)
        {:converse, :buffered}

      body when is_map(body) ->
        {_provider_mod, builder, _old} = Map.fetch!(@fixture_providers, kind)
        assert_wrapper_buffered_same(builder, body, model)
        {kind, :buffered}

      _body ->
        :skipped
    end
  end

  defp compare_stream_fixture(kind, transcript, model) do
    case replay_stream(kind, transcript, model) do
      {:ok, chunks, metadata} -> compare_stream_chunks(kind, chunks, metadata, model)
      :error -> :undecodable
    end
  end

  defp compare_stream_chunks(:converse, chunks, metadata, model) do
    opts = [context: @context, model: model]

    reduction =
      [source: :stream, model: model, context: @context]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    assert_same(
      outcome(fn -> ConverseBuilder.to_response(reduction, []) end),
      outcome(fn -> DefaultBuilder.build_response(chunks, metadata, opts) end),
      {:converse, :stream, model.id}
    )

    {:converse, :stream}
  end

  defp compare_stream_chunks(kind, chunks, metadata, model) do
    {_provider_mod, builder, old} = Map.fetch!(@fixture_providers, kind)

    reduction =
      [source: :stream, model: model, context: @context]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    assert_stream_same(builder, old, reduction, {kind, model.id})
    {kind, :stream}
  end

  defp replay_stream(kind, transcript, model) do
    provider_mod =
      if kind == :converse,
        do: ReqLLM.Providers.AmazonBedrock,
        else: @fixture_providers |> Map.fetch!(kind) |> elem(0)

    {:ok, server} = StreamServer.start_link(provider_mod: provider_mod, model: model)

    feeder = Task.async(fn -> Enum.each(transcript.events, &feed(server, &1)) end)

    result =
      case drain(server, []) do
        {:ok, chunks} ->
          {:ok, metadata} = StreamServer.await_metadata(server, 5_000)
          {:ok, chunks, metadata}

        :error ->
          :error
      end

    Task.await(feeder)
    if Process.alive?(server), do: GenServer.stop(server, :normal)
    result
  end

  defp feed(server, event) do
    case event do
      {:status, code} -> StreamServer.http_event(server, {:status, code})
      {:headers, headers} -> StreamServer.http_event(server, {:headers, headers})
      {:data, binary} -> StreamServer.http_event(server, {:data, binary})
      {:done, :ok} -> StreamServer.http_event(server, :done)
      _event -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp drain(server, acc) do
    case StreamServer.next(server, 5_000) do
      {:ok, chunk} -> drain(server, [chunk | acc])
      :halt -> {:ok, Enum.reverse(acc)}
      {:error, _reason} -> :error
    end
  end

  defp protocol("amazon_bedrock", %Transcript{request: request}) do
    path = request |> request_url() |> URI.parse() |> Map.get(:path) || ""

    if String.match?(path, ~r{/model/[^/]+/converse(-stream)?$}), do: :converse, else: :other
  end

  defp protocol(provider, %Transcript{request: request}) do
    if String.contains?(request_url(request), "/chat/completions"), do: provider, else: :other
  end

  defp request_url(request),
    do: to_string(Map.get(request, "url") || Map.get(request, :url) || "")

  defp fixture_model(provider, %Transcript{model_spec: spec}) do
    case ReqLLM.model(spec) do
      {:ok, model} ->
        model

      _error ->
        LLMDB.Model.new!(%{
          provider: String.to_existing_atom(provider),
          id: spec |> String.split(":", parts: 2) |> List.last()
        })
    end
  end

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  defp assert_same(new, old, label) do
    assert normalize(new) == normalize(old), "#{inspect(label, limit: 8)} differs"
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

  defp minimax_detail(text, index, extra) do
    struct!(
      Message.ReasoningDetails,
      Map.merge(
        %{
          text: text,
          signature: nil,
          encrypted?: false,
          provider: :minimax,
          format: "minimax-response-v1",
          index: index,
          provider_data: %{}
        },
        extra
      )
    )
  end

  defp wrapper_edge_cases(model) do
    usage = %{input_tokens: 3, output_tokens: 2, cached_input: 1, reasoning: 1}

    [
      {:empty, [], %{}},
      {:nil_metadata, [StreamChunk.text("Hi")], nil},
      {:text, [StreamChunk.text("Hel"), StreamChunk.text("lo")],
       %{finish_reason: :stop, usage: usage, response_id: "r_1"}},
      {:watermark_true, [StreamChunk.text("Hi")],
       %{headers: [{"x-watermark", "true"}], provider_meta: %{"a" => 1}}},
      {:watermark_false_map, [StreamChunk.text("Hi")], %{headers: %{"X-Watermark" => ["false"]}}},
      {:watermark_mixed, [StreamChunk.text("Hi")],
       %{headers: [{"x-watermark", "true"}, {"x-watermark", "false"}]}},
      {:nil_provider_meta, [StreamChunk.text("Hi")], %{provider_meta: nil}},
      {:reasoning,
       [
         StreamChunk.thinking("Th", %{signature: "sig"}),
         StreamChunk.thinking("ink"),
         StreamChunk.text("Hello")
       ], %{finish_reason: "stop", usage: usage}},
      {:citations, [StreamChunk.text("Cited")],
       %{provider_meta: %{"citations" => ["https://example.com"]}, finish_reason: "stop"}},
      {:annotations,
       [
         StreamChunk.text("Cited"),
         StreamChunk.meta(%{annotations: [%{"type" => "url_citation", "url" => "u"}]})
       ], %{}},
      {:tool_call,
       [
         StreamChunk.tool_call("lookup", %{}, %{id: "call_1", index: 0, start: true}),
         StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: ~s({"q":"x"})}}),
         StreamChunk.meta(%{finish_reason: :tool_calls})
       ], %{finish_reason: :tool_calls}},
      {:minimax_fragments,
       [
         StreamChunk.text("Hi"),
         StreamChunk.meta(%{
           reasoning_details: [
             minimax_detail("Th", 0, %{}),
             minimax_detail("ink", 0, %{provider_data: %{"x" => 1}}),
             minimax_detail("Sig", 1, %{signature: "s1"}),
             minimax_detail("ned", 2, %{signature: "s1", encrypted?: true}),
             %Message.ReasoningDetails{text: "other", provider: model.provider, index: 0},
             minimax_detail(nil, 3, %{})
           ]
         })
       ], %{}},
      {:minimax_thinking_chunks,
       [
         StreamChunk.thinking("A", %{provider: :minimax, format: "minimax-response-v1"}),
         StreamChunk.thinking("B", %{provider: :minimax, format: "minimax-response-v1"}),
         StreamChunk.text("C")
       ], %{}},
      {:object_part,
       [
         StreamChunk.text("{\"a\":"),
         StreamChunk.thinking("plan"),
         StreamChunk.content_part(%ContentPart{type: :object}),
         StreamChunk.text("1}")
       ], %{finish_reason: :stop}},
      {:object_part_no_thinking,
       [
         StreamChunk.content_part(%ContentPart{type: :object}),
         StreamChunk.text("{\"a\":1}")
       ], %{}},
      {:error_terminal, [StreamChunk.text("Hel")], %{error: :overloaded}},
      {:cancelled, [StreamChunk.text("Hel")], %{finish_reason: :cancelled}}
    ]
  end

  defp xai_bodies do
    message = fn extra ->
      %{
        "id" => "chatcmpl_x",
        "model" => "grok-4",
        "object" => "chat.completion",
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => Map.merge(%{"role" => "assistant"}, extra)
          }
        ],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
      }
    end

    [
      message.(%{"content" => "Hello"}),
      message.(%{"content" => "Hello", "reasoning_content" => "Think"}),
      Map.put(message.(%{"content" => "Cited"}), "citations", ["https://example.com"]),
      message.(%{
        "content" => nil,
        "tool_calls" => [
          %{
            "id" => "call_1",
            "type" => "function",
            "function" => %{"name" => "lookup", "arguments" => ~s({"q":"x"})}
          }
        ]
      }),
      %{"choices" => []}
    ]
  end

  defp converse_body(content, extra \\ %{}) do
    Map.merge(
      %{
        "output" => %{"message" => %{"role" => "assistant", "content" => content}},
        "stopReason" => "end_turn",
        "usage" => %{"inputTokens" => 4, "outputTokens" => 2, "totalTokens" => 6}
      },
      extra
    )
  end

  defp converse_bodies do
    tool_use = fn id, name, input ->
      %{"toolUse" => %{"toolUseId" => id, "name" => name, "input" => input}}
    end

    reasoning = %{
      "reasoningContent" => %{"reasoningText" => %{"text" => "Think", "signature" => "sig_1"}}
    }

    [
      converse_body([%{"text" => "Hello"}]),
      put_in(
        converse_body([
          reasoning,
          %{"text" => "Hello"},
          tool_use.("t1", "lookup", %{"q" => "x"})
        ]),
        ["output", "messageId"],
        "msg_2"
      ),
      converse_body([%{"reasoningContent" => %{"reasoningText" => %{"text" => "Unsigned"}}}]),
      converse_body([%{"reasoningContent" => %{"redactedContent" => "cmVk"}}, reasoning]),
      converse_body([%{"reasoningContent" => %{"reasoningText" => %{"text" => ""}}}]),
      converse_body(
        [
          %{"text" => "I will call"},
          tool_use.("t1", "lookup", %{"q" => "a", "n" => [1, 2]}),
          tool_use.("t2", "lookup", %{"q" => "b"}),
          tool_use.("t3", "lookup", %{"q" => "a", "n" => [1, 2]}),
          tool_use.(nil, "other", nil),
          tool_use.("t5", "list_input", [1, 2])
        ],
        %{"stopReason" => "tool_use"}
      ),
      converse_body([tool_use.("so", "structured_output", %{"name" => "Ada", "age" => 36})], %{
        "stopReason" => "tool_use"
      }),
      converse_body([%{"text" => ~s({"name":"Ada","age":36})}]),
      converse_body([%{"text" => ~s({"name": null, "parameters": null})}, %{"text" => "kept"}]),
      converse_body([%{"text" => ""}, %{"image" => %{"format" => "png"}}, %{"unknown" => 1}]),
      converse_body([
        %{"text" => "Before "},
        %{
          "citationsContent" => %{
            "content" => [%{"text" => "cited"}],
            "citations" => [
              %{"title" => "doc", "location" => %{"documentChar" => %{"start" => 0}}}
            ]
          }
        },
        %{"citationsContent" => %{"content" => [], "citations" => []}}
      ]),
      converse_body([%{"text" => "Hello"}], %{
        "usage" => %{
          "inputTokens" => 10,
          "outputTokens" => 5,
          "cacheReadInputTokens" => 7,
          "cacheWriteInputTokens" => 3,
          "cacheDetails" => [%{"ttl" => "5m", "inputTokens" => 3}]
        },
        "trace" => %{"guardrail" => %{"modelOutput" => ["x"]}}
      }),
      converse_body([%{"text" => "Hello"}], %{"usage" => nil}),
      converse_body([%{"text" => "Hello"}], %{"usage" => %{}}),
      converse_body([], %{"stopReason" => "guardrail_intervened"}),
      %{"output" => %{}, "stopReason" => "content_filtered"},
      %{"output" => %{"message" => %{"role" => "user", "content" => nil}}},
      %{},
      converse_body([%{"text" => "Hello"}], %{"usage" => "bad"}),
      converse_body([%{"text" => 42}]),
      converse_body([%{"text" => nil}]),
      converse_body([%{"text" => "x"}], %{"output" => "bad"})
    ] ++
      for reason <- [
            "end_turn",
            "tool_use",
            "max_tokens",
            "model_context_window_exceeded",
            "stop_sequence",
            "content_filtered",
            "guardrail_intervened",
            "malformed_model_output",
            "malformed_tool_use",
            "other",
            nil
          ] do
        converse_body([%{"text" => "Hello"}], %{"stopReason" => reason})
      end
  end
end

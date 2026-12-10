defmodule ReqLLM.Test.SharedDecode.OldExtract do
  @moduledoc """
  The `extract_and_set_object` definitions that roadmap step V2-15B replaced
  with `ReqLLM.Provider.ObjectExtraction.put_tool_call_object/2`, copied
  verbatim as the reference for the equality test. Roadmap step V2-11
  replaced the Bedrock Converse builder copy, `amazon_bedrock_converse/2`,
  the default decoder helper, `defaults_extract_from_tool_calls/2`, and the
  Anthropic structured output helper, `anthropic_find_structured_output/2`,
  which now call `put_tool_call_object/2` and `tool_call_object/2`.

  Roadmap step V2-19A replaced three provider rules with named rules of
  `tool_call_object/3`: the Z.AI tool call reader, `zai_extract_from_tool_calls/2`
  (`pick: :first`); the xAI `extract_and_set_object/2` with its text reader,
  `xai_extract_and_set_object/2` (`text: :without_tool_calls`); and the JSON
  schema branch of the native Anthropic `StructuredOutput.extract_and_set_object/2`,
  `anthropic_structured_output_extract_and_set_object/2`
  (`text: :first_text_part`). Inline comments in function bodies were removed;
  the code is unchanged.
  """

  def azure_openai(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  def google_vertex_openai_compat(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  def amazon_bedrock_openai(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  def amazon_bedrock_converse(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  def defaults_extract_from_tool_calls(response, opts) do
    response
    |> ReqLLM.Response.tool_calls()
    |> ReqLLM.ToolCall.find_args("structured_output", opts)
  end

  def anthropic_find_structured_output(response, opts) do
    response
    |> ReqLLM.Response.tool_calls()
    |> ReqLLM.ToolCall.find_args("structured_output", opts)
  end

  def anthropic_adapter_helpers(response) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output")

    %{response | object: extracted_object}
  end

  def zai_extract_from_tool_calls(response, opts) do
    case response.message do
      %ReqLLM.Message{tool_calls: [%ReqLLM.ToolCall{function: %{arguments: args_json}} | _]}
      when is_binary(args_json) ->
        case ReqLLM.JSON.decode(args_json, opts) do
          {:ok, args} -> args
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end

  def xai_extract_and_set_object(response, opts) do
    extracted_object =
      case ReqLLM.Response.tool_calls(response) do
        [] ->
          xai_extract_from_content(response, opts)

        tool_calls ->
          ReqLLM.ToolCall.find_args(tool_calls, "structured_output", opts)
      end

    %{response | object: extracted_object}
  end

  defp xai_extract_from_content(response, opts) do
    %ReqLLM.Message{content: content_parts} = response.message

    content_parts
    |> Enum.find_value(fn
      %ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text) ->
        xai_parse_json_defensively(text, opts)

      _ ->
        nil
    end)
  end

  defp xai_parse_json_defensively(text, opts) when is_binary(text) do
    case ReqLLM.JSON.decode(text, opts) do
      {:ok, parsed_object} when is_map(parsed_object) -> parsed_object
      _ -> nil
    end
  end

  def anthropic_structured_output_extract_and_set_object(response, opts) do
    provider_opts = anthropic_normalize_provider_opts(opts)
    output_format = anthropic_get_output_format(provider_opts)

    extracted_object =
      if is_map(output_format) and output_format[:type] == "json_schema" do
        case response.message do
          %ReqLLM.Message{content: content} ->
            text_content =
              Enum.find(content, fn
                %ReqLLM.Message.ContentPart{type: :text} -> true
                _ -> false
              end)

            case text_content do
              %ReqLLM.Message.ContentPart{text: text} ->
                case ReqLLM.JSON.decode(text, opts) do
                  {:ok, json} -> json
                  _ -> ReqLLM.Provider.ObjectExtraction.tool_call_object(response, opts)
                end

              _ ->
                ReqLLM.Provider.ObjectExtraction.tool_call_object(response, opts)
            end

          _ ->
            ReqLLM.Provider.ObjectExtraction.tool_call_object(response, opts)
        end
      else
        ReqLLM.Provider.ObjectExtraction.tool_call_object(response, opts)
      end

    %{response | object: extracted_object}
  end

  defp anthropic_normalize_provider_opts(opts) when is_list(opts) do
    Keyword.get(opts, :provider_options, [])
  end

  defp anthropic_normalize_provider_opts(opts) when is_map(opts) do
    provider_opts = Map.get(opts, :provider_options, [])

    cond do
      Keyword.keyword?(provider_opts) -> provider_opts
      is_map(provider_opts) -> Map.to_list(provider_opts)
      true -> provider_opts
    end
  end

  defp anthropic_get_output_format(provider_opts) when is_list(provider_opts) do
    Keyword.get(provider_opts, :output_format)
  end

  defp anthropic_get_output_format(provider_opts) when is_map(provider_opts) do
    provider_opts[:output_format]
  end
end

defmodule ReqLLM.Test.SharedDecode.NewRule do
  @moduledoc """
  The calls that replaced the provider rules in roadmap step V2-19A.
  """

  alias ReqLLM.Provider.ObjectExtraction

  def zai_tool_calls(response, opts),
    do: ObjectExtraction.tool_call_object(response, opts, pick: :first)

  def xai(response, opts),
    do: ObjectExtraction.put_tool_call_object(response, opts, text: :without_tool_calls)
end

defmodule ReqLLM.Test.SharedDecode.OldAzureOpenAI do
  @moduledoc """
  `ReqLLM.Providers.Azure.OpenAI.parse_response/3` before V2-15B.
  """

  alias ReqLLM.Provider.Defaults

  def parse_response(body, model, opts) do
    context = opts[:context] || %ReqLLM.Context{messages: []}
    operation = opts[:operation]

    {:ok, response} = Defaults.decode_response_body_openai_format(body, model)

    merged_response = ReqLLM.Context.merge_response(context, response)

    final_response =
      if operation == :object do
        extract_and_set_object(merged_response, opts)
      else
        merged_response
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
end

defmodule ReqLLM.Test.SharedDecode.OldVertexOpenAICompat do
  @moduledoc """
  `ReqLLM.Providers.GoogleVertex.OpenAICompat.parse_response/3` before V2-15B.
  Inline comments in function bodies were removed; the code is unchanged.
  """

  alias ReqLLM.Provider.Defaults

  def parse_response([body], model, opts) when is_map(body) do
    parse_response(body, model, opts)
  end

  def parse_response(%{"error" => _} = body, %LLMDB.Model{} = _model, _opts) do
    {status, reason} = extract_api_error(body)

    {:error,
     ReqLLM.Error.API.Request.exception(
       status: status,
       reason: reason,
       response_body: body
     )}
  end

  def parse_response(body, %LLMDB.Model{} = model, opts) when is_map(body) do
    {:ok, response} = Defaults.decode_response_body_openai_format(body, model)

    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    final_response =
      if opts[:operation] == :object do
        extract_and_set_object(merged_response, opts)
      else
        merged_response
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

  defp extract_api_error(%{"error" => %{"message" => message, "code" => code}})
       when is_binary(message) and is_integer(code) do
    {code, message}
  end

  defp extract_api_error(%{"error" => %{"message" => message}}) when is_binary(message) do
    {nil, message}
  end

  defp extract_api_error(%{"error" => %{"code" => code}}) when is_integer(code) do
    {code, "API error (code: #{code})"}
  end

  defp extract_api_error(%{"error" => message}) when is_binary(message) do
    {nil, message}
  end

  defp extract_api_error(%{"error" => _}) do
    {nil, "Unknown API error"}
  end
end

defmodule ReqLLM.Test.SharedDecode.OldBedrockOpenAI do
  @moduledoc """
  `ReqLLM.Providers.AmazonBedrock.OpenAI.parse_response/2` before V2-15B.
  Inline comments in function bodies were removed; the code is unchanged.
  """

  def parse_response(body, opts) when is_map(body) do
    with {:ok, choices} <- Map.fetch(body, "choices"),
         [choice | _] <- choices,
         {:ok, message_data} <- Map.fetch(choice, "message") do
      message = parse_message(message_data)

      usage = Map.get(body, "usage", %{})

      finish_reason = parse_finish_reason(Map.get(choice, "finish_reason"))

      response = %ReqLLM.Response{
        id: Map.get(body, "id", "unknown"),
        model: Map.get(body, "model", opts[:model] || "openai.gpt-oss-20b-1:0"),
        context: %ReqLLM.Context{messages: [message]},
        message: message,
        stream?: false,
        stream: nil,
        usage: parse_usage(usage),
        finish_reason: finish_reason,
        provider_meta: Map.drop(body, ["choices", "usage", "id", "model"])
      }

      final_response =
        if opts[:operation] == :object do
          extract_and_set_object(response, opts)
        else
          response
        end

      {:ok, final_response}
    else
      :error -> {:error, "Invalid OpenAI response format"}
      [] -> {:error, "Empty choices array"}
    end
  end

  defp extract_and_set_object(response, opts) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output", opts)

    %{response | object: extracted_object}
  end

  defp parse_message(%{"role" => role, "content" => content} = data) do
    tool_calls =
      if tc_data = Map.get(data, "tool_calls") do
        Enum.map(tc_data, fn tc ->
          ReqLLM.ToolCall.new(
            tc["id"],
            get_in(tc, ["function", "name"]),
            get_in(tc, ["function", "arguments"]) || "{}"
          )
        end)
      end

    content_parts =
      if content && content != "" do
        [%ReqLLM.Message.ContentPart{type: :text, text: content}]
      else
        []
      end

    message = %ReqLLM.Message{
      role: parse_role(role),
      content: content_parts
    }

    if tool_calls do
      %{message | tool_calls: tool_calls}
    else
      message
    end
  end

  defp parse_role("assistant"), do: :assistant
  defp parse_role("user"), do: :user
  defp parse_role("system"), do: :system
  defp parse_role("tool"), do: :tool
  defp parse_role(_), do: :assistant

  defp parse_usage(%{"prompt_tokens" => input, "completion_tokens" => output} = usage) do
    cached = get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: input + output,
      cached_tokens: cached,
      reasoning_tokens: 0
    }
  end

  defp parse_usage(_), do: nil

  defp parse_finish_reason("stop"), do: :stop
  defp parse_finish_reason("length"), do: :length
  defp parse_finish_reason("tool_calls"), do: :tool_calls
  defp parse_finish_reason(_), do: :stop
end

defmodule ReqLLM.Test.SharedDecode.OldAnthropicAdapterHelpers do
  @moduledoc """
  `ReqLLM.Providers.Anthropic.AdapterHelpers.decode_platform_response/4` and
  its object step before V2-15B. Calls to public `AdapterHelpers` functions
  that did not change are qualified with the module name.
  """

  alias ReqLLM.Providers.Anthropic.AdapterHelpers

  def decode_platform_response(body, model_id, opts, json_schema_supported?) do
    model = LLMDB.Model.new!(%{id: model_id, provider: :anthropic})

    {:ok, response} = ReqLLM.Providers.Anthropic.Response.decode_response(body, model)
    input_context = opts[:context] || %ReqLLM.Context{messages: []}
    merged_response = ReqLLM.Context.merge_response(input_context, response)

    {:ok, put_platform_object(merged_response, opts, json_schema_supported?)}
  end

  defp put_platform_object(response, opts, json_schema_supported?) do
    cond do
      opts[:operation] == :object and
          AdapterHelpers.platform_structured_output_mode(opts, json_schema_supported?) ==
            :json_schema ->
        AdapterHelpers.extract_object_from_text(response, opts)

      opts[:operation] == :object ->
        extract_and_set_object(response)

      true ->
        response
    end
  end

  def extract_and_set_object(response) do
    extracted_object =
      response
      |> ReqLLM.Response.tool_calls()
      |> ReqLLM.ToolCall.find_args("structured_output")

    %{response | object: extracted_object}
  end
end

defmodule ReqLLM.Providers.SharedDecodeEqualityTest do
  @moduledoc """
  Roadmap step V2-15B. The Azure OpenAI, Google Vertex OpenAI-compatible,
  Amazon Bedrock OpenAI, and Anthropic platform `extract_and_set_object`
  copies now call `ReqLLM.Provider.ObjectExtraction`. Each comparison runs
  the old code (copied above) and the new code on the same input and compares
  the full result. Generated response ids and tool call ids are compared by
  shape.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.ObjectExtraction
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.Anthropic.AdapterHelpers
  alias ReqLLM.Providers.Azure
  alias ReqLLM.Providers.GoogleVertex.OpenAICompat
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk
  alias ReqLLM.Test.SharedDecode.NewRule
  alias ReqLLM.Test.SharedDecode.OldAnthropicAdapterHelpers
  alias ReqLLM.Test.SharedDecode.OldAzureOpenAI
  alias ReqLLM.Test.SharedDecode.OldBedrockOpenAI
  alias ReqLLM.Test.SharedDecode.OldExtract
  alias ReqLLM.Test.SharedDecode.OldVertexOpenAICompat
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.VCR
  alias ReqLLM.ToolCall

  @moduletag :capture_log

  @context Context.new([Context.user("Hi")])
  @openai_model LLMDB.Model.new!(%{provider: :openai, id: "gpt-4o"})
  @fixture_glob "test/support/fixtures/{azure,google_vertex,amazon_bedrock}/**/*.json"

  @extract_pairs [
    {:azure_openai, &OldExtract.azure_openai/2, &ObjectExtraction.put_tool_call_object/2},
    {:google_vertex_openai_compat, &OldExtract.google_vertex_openai_compat/2,
     &ObjectExtraction.put_tool_call_object/2},
    {:amazon_bedrock_openai, &OldExtract.amazon_bedrock_openai/2,
     &ObjectExtraction.put_tool_call_object/2},
    {:amazon_bedrock_converse, &OldExtract.amazon_bedrock_converse/2,
     &ObjectExtraction.put_tool_call_object/2},
    {:defaults_extract_from_tool_calls, &OldExtract.defaults_extract_from_tool_calls/2,
     &ObjectExtraction.tool_call_object/2},
    {:anthropic_find_structured_output, &OldExtract.anthropic_find_structured_output/2,
     &ObjectExtraction.tool_call_object/2},
    {:zai_extract_from_tool_calls, &OldExtract.zai_extract_from_tool_calls/2,
     &NewRule.zai_tool_calls/2},
    {:xai_extract_and_set_object, &OldExtract.xai_extract_and_set_object/2, &NewRule.xai/2},
    {:anthropic_structured_output_extract_and_set_object,
     &OldExtract.anthropic_structured_output_extract_and_set_object/2,
     &ReqLLM.Providers.Anthropic.StructuredOutput.extract_and_set_object/2}
  ]

  describe "extract_and_set_object replacements" do
    test "every response and option set gives the old object" do
      count =
        for response <- responses(), opts <- extract_options(), reduce: 0 do
          acc ->
            for {label, old, new} <- @extract_pairs do
              assert_same(
                outcome(fn -> new.(response, opts) end),
                outcome(fn -> old.(response, opts) end),
                {label, response, opts}
              )
            end

            assert_same(
              outcome(fn -> AdapterHelpers.extract_and_set_object(response) end),
              outcome(fn -> OldExtract.anthropic_adapter_helpers(response) end),
              {:anthropic_adapter_helpers, response}
            )

            acc + length(@extract_pairs) + 1
        end

      assert count >= 7 * length(responses()) * length(extract_options())
    end

    test "the response table reaches each kind of result" do
      objects =
        for response <- responses(), opts <- extract_options() do
          outcome(fn -> ObjectExtraction.put_tool_call_object(response, opts) end)
        end

      assert Enum.any?(objects, &match?(%Response{object: %{"name" => _}}, &1))
      assert Enum.any?(objects, &match?(%Response{object: [_ | _]}, &1))
      assert Enum.any?(objects, &match?(%Response{object: nil}, &1))
      assert Enum.any?(objects, &match?({:raised, _}, &1))
    end
  end

  describe "parse_response on synthetic OpenAI Chat bodies" do
    test "Azure, Vertex, and Bedrock give the old response" do
      for body <- chat_bodies(), opts <- parse_options() do
        compare_openai_body(body, @openai_model, opts)
      end
    end
  end

  describe "recorded fixtures" do
    test "every Azure, Vertex, and Bedrock fixture gives the old response" do
      counts =
        @fixture_glob
        |> Path.wildcard()
        |> Enum.reduce(%{}, fn path, counts ->
          Enum.reduce(compare_fixture(path), counts, fn {kind, n}, acc ->
            Map.update(acc, kind, n, &(&1 + n))
          end)
        end)

      IO.puts("\nshared decode fixture comparisons: #{inspect(counts)}")

      assert Map.get(counts, :openai_buffered, 0) > 0
      assert Map.get(counts, :openai_stream, 0) > 0
      assert Map.get(counts, :bedrock_event_stream, 0) > 0
      assert Map.get(counts, :anthropic_buffered, 0) > 0
    end
  end

  defp compare_fixture(path) do
    case VCR.load(path) do
      {:ok, transcript} ->
        if Transcript.streaming?(transcript) do
          compare_stream_fixture(transcript, path)
        else
          compare_buffered_fixture(transcript, path)
        end

      _error ->
        []
    end
  end

  defp compare_buffered_fixture(transcript, path) do
    model = fixture_model(transcript)

    case VCR.replay_response_body(transcript) do
      %{"choices" => _} = body ->
        n =
          for opts <- parse_options(), reduce: 0 do
            acc -> acc + compare_openai_body(body, model, opts)
          end

        [openai_buffered: n]

      %{"error" => _} = body ->
        for opts <- parse_options() do
          assert_same(
            outcome(fn -> OpenAICompat.parse_response(body, model, opts) end),
            outcome(fn -> OldVertexOpenAICompat.parse_response(body, model, opts) end),
            {:vertex_error, path}
          )
        end

        [error_body: length(parse_options())]

      %{"type" => "message", "content" => _} = body ->
        [anthropic_buffered: compare_anthropic_body(body, model.id, path)]

      _other ->
        []
    end
  end

  defp compare_openai_body(body, model, opts) do
    assert_same(
      outcome(fn -> Azure.OpenAI.parse_response(body, model, opts) end),
      outcome(fn -> OldAzureOpenAI.parse_response(body, model, opts) end),
      {:azure, opts, body}
    )

    assert_same(
      outcome(fn -> OpenAICompat.parse_response(body, model, opts) end),
      outcome(fn -> OldVertexOpenAICompat.parse_response(body, model, opts) end),
      {:vertex, opts, body}
    )

    assert_same(
      outcome(fn -> OpenAICompat.parse_response([body], model, opts) end),
      outcome(fn -> OldVertexOpenAICompat.parse_response([body], model, opts) end),
      {:vertex_list, opts, body}
    )

    bedrock_opts = Keyword.put(opts, :model, model.id)

    assert_same(
      outcome(fn -> AmazonBedrock.OpenAI.parse_response(body, bedrock_opts) end),
      outcome(fn -> OldBedrockOpenAI.parse_response(body, bedrock_opts) end),
      {:bedrock, opts, body}
    )

    bedrock_map_opts = Map.new(bedrock_opts)

    assert_same(
      outcome(fn -> AmazonBedrock.OpenAI.parse_response(body, bedrock_map_opts) end),
      outcome(fn -> OldBedrockOpenAI.parse_response(body, bedrock_map_opts) end),
      {:bedrock_map_opts, opts, body}
    )

    5
  end

  defp compare_anthropic_body(body, model_id, path) do
    for opts <- anthropic_options(), supported? <- [true, false], reduce: 0 do
      acc ->
        assert_same(
          outcome(fn ->
            AdapterHelpers.decode_platform_response(body, model_id, opts, supported?)
          end),
          outcome(fn ->
            OldAnthropicAdapterHelpers.decode_platform_response(body, model_id, opts, supported?)
          end),
          {:anthropic, opts, supported?, path}
        )

        acc + 1
    end
  end

  defp compare_stream_fixture(transcript, path) do
    url = request_url(transcript)
    model = fixture_model(transcript)

    cond do
      String.contains?(url, "/chat/completions") ->
        chunks =
          transcript
          |> Transcript.joined_data()
          |> ReqLLM.Streaming.SSE.parse_sse_binary()
          |> Enum.flat_map(&Azure.OpenAI.decode_stream_event(&1, model))

        [openai_stream: compare_stream_chunks(chunks, model, path)]

      String.contains?(url, "invoke-with-response-stream") and String.contains?(url, "openai") ->
        {:ok, events, _rest} =
          transcript
          |> Transcript.joined_data()
          |> AmazonBedrock.AWSEventStream.parse_binary()

        chunks = Enum.flat_map(events, &bedrock_stream_chunks/1)
        [bedrock_event_stream: compare_stream_chunks(chunks, model, path)]

      true ->
        []
    end
  end

  defp bedrock_stream_chunks(event) do
    case AmazonBedrock.OpenAI.parse_stream_chunk(event, %{}) do
      {:ok, nil} -> []
      {:ok, chunks} when is_list(chunks) -> chunks
      {:ok, chunk} -> [chunk]
      {:error, _} -> []
    end
  end

  defp compare_stream_chunks(chunks, model, path) do
    {:ok, response} =
      DefaultBuilder.build_response(chunks, stream_metadata(chunks),
        context: @context,
        model: model
      )

    for response <- [response, %{response | object: nil}], opts <- extract_options(), reduce: 0 do
      acc ->
        for {label, old, new} <- @extract_pairs do
          assert_same(
            outcome(fn -> new.(response, opts) end),
            outcome(fn -> old.(response, opts) end),
            {label, opts, path}
          )
        end

        assert_same(
          AdapterHelpers.extract_and_set_object(response),
          OldExtract.anthropic_adapter_helpers(response),
          {:anthropic_adapter_helpers, path}
        )

        acc + length(@extract_pairs) + 1
    end
  end

  defp stream_metadata(chunks) do
    Enum.reduce(chunks, %{}, fn
      %StreamChunk{type: :meta, metadata: metadata}, acc ->
        Map.merge(acc, Map.take(metadata, [:usage, :finish_reason, :response_id, :provider_meta]))

      _chunk, acc ->
        acc
    end)
  end

  defp request_url(%Transcript{request: request}),
    do: to_string(Map.get(request, "url") || Map.get(request, :url) || "")

  defp fixture_model(%Transcript{model_spec: spec}) do
    case LLMDB.model(to_string(spec)) do
      {:ok, model} ->
        model

      _error ->
        LLMDB.Model.new!(%{
          provider: :openai,
          id: spec |> to_string() |> String.split(":") |> List.last()
        })
    end
  end

  defp parse_options do
    [
      [context: @context, operation: :chat],
      [context: @context, operation: :object],
      [operation: :object],
      [context: @context, operation: :object, json_repair: false],
      [
        context: @context,
        operation: :object,
        provider_options: [response_format: %{type: "json_schema", json_schema: %{}}]
      ]
    ]
  end

  defp anthropic_options do
    [
      [context: @context, operation: :chat],
      [context: @context, operation: :object],
      [context: @context, operation: :object, json_repair: false],
      [context: @context, operation: :object, anthropic_structured_output_mode: :json_schema],
      [context: @context, operation: :object, anthropic_structured_output_mode: :tool],
      [
        context: @context,
        operation: :object,
        provider_options: [anthropic_structured_output_mode: :json_schema]
      ]
    ]
  end

  defp extract_options do
    [
      [],
      [json_repair: false],
      [json_repair: true],
      [operation: :object],
      [provider_options: [response_format: %{type: "json_schema"}]],
      [provider_options: [response_format: %{"type" => "json_schema"}]],
      [provider_options: [output_format: %{type: "json_schema"}]],
      [anthropic_structured_output_mode: :json_schema],
      %{operation: :object},
      %{json_repair: false}
    ]
  end

  defp tool_call(name, args, id \\ "call_1"), do: ToolCall.new(id, name, args)

  defp response(content, tool_calls) do
    message = %Message{role: :assistant, content: content, tool_calls: tool_calls}

    %Response{
      id: "resp_1",
      model: "gpt-4o",
      context: %Context{messages: [message]},
      message: message,
      object: %{"stale" => true}
    }
  end

  defp text(value), do: ContentPart.text(value)

  defp responses do
    object = ~s({"name":"Ada","age":36})
    nested = ~s({"person":{"name":"Ada","tags":["a","b"],"address":{"city":"London"}}})

    [
      response([], [tool_call("structured_output", object)]),
      response([], [tool_call("structured_output", nested)]),
      response([], [tool_call("structured_output", ~s([1,2,{"a":3}]))]),
      response([], [tool_call("structured_output", ~s({"name":"Ada",}))]),
      response([], [tool_call("structured_output", ~s(```json\n{"name":"Ada"}\n```))]),
      response([], [tool_call("structured_output", "not json at all")]),
      response([], [tool_call("structured_output", "")]),
      response([], [tool_call("structured_output", nil)]),
      response([], [tool_call("structured_output", %{"name" => "Ada"})]),
      response([], [tool_call("structured_output", "null")]),
      response([], [tool_call("structured_output", "42")]),
      response([text(object)], []),
      response([text("```json\n" <> object <> "\n```")], nil),
      response([text("Here you go: " <> object)], []),
      response([text(object)], [tool_call("other_tool", ~s({"x":1}))]),
      response([], [
        tool_call("lookup", ~s({"q":"x"}), "call_a"),
        tool_call("structured_output", object, "call_b")
      ]),
      response([], [
        tool_call("structured_output", ~s({"name":"First"}), "call_a"),
        tool_call("structured_output", ~s({"name":"Second"}), "call_b")
      ]),
      response([text("thinking"), text(object)], [tool_call("structured_output", nested)]),
      response([], []),
      response([], nil),
      response(nil, nil),
      %Response{id: "resp_2", model: "gpt-4o", context: @context, message: nil},
      %{response([], []) | message: %{tool_calls: []}}
    ]
  end

  defp chat_bodies do
    object_args = ~s({"name":"Ada","age":36})

    [
      chat_body(%{"content" => "Hello"}, "stop"),
      chat_body(%{"content" => object_args}, "stop"),
      chat_body(%{"content" => "```json\n" <> object_args <> "\n```"}, "stop"),
      chat_body(%{"content" => nil}, "length"),
      chat_body(%{"content" => ""}, "content_filter"),
      chat_body(
        %{"content" => nil, "tool_calls" => [openai_tool("structured_output", object_args)]},
        "tool_calls"
      ),
      chat_body(
        %{
          "content" => "Sure",
          "reasoning_content" => "thinking",
          "tool_calls" => [
            openai_tool("lookup", ~s({"q":"x"})),
            openai_tool("structured_output", ~s([{"a":1}]), "call_2")
          ]
        },
        "tool_calls"
      ),
      chat_body(
        %{"content" => nil, "tool_calls" => [openai_tool("structured_output", "{bad json")]},
        "tool_calls"
      ),
      %{"id" => "chatcmpl-empty", "model" => "gpt-4o", "choices" => []},
      %{"id" => "chatcmpl-none", "model" => "gpt-4o"}
    ]
  end

  defp chat_body(message, finish_reason) do
    %{
      "id" => "chatcmpl-1",
      "object" => "chat.completion",
      "model" => "gpt-4o",
      "choices" => [
        %{
          "index" => 0,
          "message" => Map.put(message, "role", "assistant"),
          "finish_reason" => finish_reason
        }
      ],
      "usage" => %{
        "prompt_tokens" => 10,
        "completion_tokens" => 5,
        "total_tokens" => 15,
        "completion_tokens_details" => %{"reasoning_tokens" => 2}
      }
    }
  end

  defp openai_tool(name, args, id \\ "call_1"),
    do: %{"id" => id, "type" => "function", "function" => %{"name" => name, "arguments" => args}}

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  defp assert_same(new, old, label) do
    assert normalize(new) == normalize(old), "#{inspect(label, limit: 5)} differs"
  end

  defp normalize(%Regex{} = regex), do: regex
  defp normalize(%Splode.Stacktrace{}), do: :stacktrace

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

      binary =~ ~r/^stream-\d+$/ ->
        {:generated, "stream-"}

      true ->
        binary
    end
  end

  defp normalize(value), do: value
end

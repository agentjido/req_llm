defmodule ReqLLM.Test.BedrockOpenAILlamaReduction.OldBedrockOpenAI do
  @moduledoc """
  `ReqLLM.Providers.AmazonBedrock.OpenAI.parse_response/2` and its private
  helpers before roadmap step V2-19A, kept as the reference for the reduction
  equality test. Inline comments in function bodies were removed; the code is
  unchanged.
  """

  alias ReqLLM.Provider.ObjectExtraction

  def parse_response(body, opts) when is_map(body) do
    with {:ok, choices} <- Map.fetch(body, "choices"),
         [choice | _] <- choices,
         {:ok, message_data} <- Map.fetch(choice, "message") do
      message = parse_message(message_data)

      usage = Map.get(body, "usage", %{})

      finish_reason =
        ReqLLM.Provider.FinishReason.normalize(
          :openai_chat_stop_default,
          Map.get(choice, "finish_reason")
        )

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
          ObjectExtraction.put_tool_call_object(response, opts)
        else
          response
        end

      {:ok, final_response}
    else
      :error -> {:error, "Invalid OpenAI response format"}
      [] -> {:error, "Empty choices array"}
    end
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
end

defmodule ReqLLM.Test.BedrockOpenAILlamaReduction.OldLlama do
  @moduledoc """
  `ReqLLM.Providers.Meta.Llama.parse_response/2` and the functions it calls
  before roadmap step V2-19A, kept as the reference for the reduction
  equality test. `bedrock_meta_parse_response/2` is the unchanged
  `ReqLLM.Providers.AmazonBedrock.Meta.parse_response/2` entry, which applies
  the guardrail defaults before it calls the Llama decode.
  """

  def bedrock_meta_parse_response(body, opts) when is_map(body) do
    body
    |> with_guardrail_defaults()
    |> parse_response(opts)
  end

  defp with_guardrail_defaults(%{"amazon-bedrock-guardrailAction" => "INTERVENED"} = body) do
    body
    |> Map.put_new("prompt_token_count", 0)
    |> Map.put_new("generation_token_count", 0)
  end

  defp with_guardrail_defaults(body), do: body

  def parse_response(body, opts) when is_map(body) do
    with {:ok, generation} <- Map.fetch(body, "generation"),
         {:ok, usage} <- extract_usage(body) do
      message = %ReqLLM.Message{
        role: :assistant,
        content: [%ReqLLM.Message.ContentPart{type: :text, text: generation}]
      }

      context = %ReqLLM.Context{messages: [message]}

      {:ok,
       %ReqLLM.Response{
         id: generate_id(),
         model: opts[:model] || "meta.llama",
         context: context,
         message: message,
         stream?: false,
         stream: nil,
         usage: usage,
         finish_reason: parse_stop_reason(body["stop_reason"]),
         provider_meta:
           Map.drop(body, [
             "generation",
             "prompt_token_count",
             "generation_token_count",
             "stop_reason"
           ])
       }}
    else
      :error -> {:error, "Invalid response format: missing required fields"}
      {:error, _reason} -> {:error, "Invalid response format"}
    end
  end

  def extract_usage(body) when is_map(body) do
    case {Map.get(body, "prompt_token_count"), Map.get(body, "generation_token_count")} do
      {input, output} when is_integer(input) and is_integer(output) ->
        {:ok,
         %{
           input_tokens: input,
           output_tokens: output,
           total_tokens: input + output,
           cached_tokens: 0,
           reasoning_tokens: 0
         }}

      _other ->
        {:error, :no_usage}
    end
  end

  def extract_usage(_body), do: {:error, :no_usage}

  def parse_stop_reason(reason), do: ReqLLM.Provider.FinishReason.normalize(:llama, reason)

  defp generate_id do
    "llama-#{:erlang.system_time(:millisecond)}-#{:rand.uniform(1000)}"
  end
end

defmodule ReqLLM.Provider.BedrockOpenAILlamaReductionTest do
  @moduledoc """
  Roadmap V2-19A: the Bedrock OpenAI-format decode and the Meta Llama native
  decode build their `ReqLLM.Response` values through
  `ReqLLM.Provider.Reduction`. Each test compares the full result of the new
  path with the code as it was before the step, kept above as reference
  modules. Generated response ids and tool call ids are compared by shape.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.OpenAI.ResponseBuilder, as: OpenAIBuilder
  alias ReqLLM.Providers.Meta.Llama
  alias ReqLLM.Providers.Meta.Llama.ResponseBuilder, as: LlamaBuilder
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamServer
  alias ReqLLM.Test.BedrockOpenAILlamaReduction.OldBedrockOpenAI
  alias ReqLLM.Test.BedrockOpenAILlamaReduction.OldLlama
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.VCR

  @moduletag :capture_log

  @context Context.new([Context.user("Hi")])

  describe "Bedrock OpenAI-format bodies" do
    test "every body gives the reference result with every option form" do
      count =
        for body <- openai_bodies(), opts <- openai_options(), reduce: 0 do
          acc ->
            assert_same(
              outcome(fn -> AmazonBedrock.OpenAI.parse_response(body, opts) end),
              outcome(fn -> OldBedrockOpenAI.parse_response(body, opts) end),
              {:openai, opts, body}
            )

            acc + 1
        end

      assert count == length(openai_bodies()) * length(openai_options())
    end

    test "the table reaches each kind of result" do
      results =
        for body <- openai_bodies(), opts <- openai_options() do
          outcome(fn -> AmazonBedrock.OpenAI.parse_response(body, opts) end)
        end

      finish_reasons =
        for {:ok, %ReqLLM.Response{finish_reason: reason}} <- results, uniq: true, do: reason

      assert Enum.sort(finish_reasons) == [:length, :stop, :tool_calls]
      assert Enum.any?(results, &match?({:ok, %ReqLLM.Response{object: %{"name" => _}}}, &1))
      assert Enum.any?(results, &match?({:ok, %ReqLLM.Response{usage: nil}}, &1))
      assert Enum.any?(results, &match?({:error, "Invalid OpenAI response format"}, &1))
      assert Enum.any?(results, &match?({:error, "Empty choices array"}, &1))
      assert Enum.any?(results, &match?({:raised, _}, &1))
    end

    test "the reduction value carries the decoded body" do
      body = openai_body(%{"role" => "assistant", "content" => "Hi"}, "content_filter")

      {:ok, reduction} = OpenAIBuilder.from_buffered(body, "m", model: "m", context: @context)

      assert reduction.source == :buffered
      assert reduction.finish_reason.raw == "content_filter"
      assert reduction.finish_reason.carried == :stop
      assert reduction.terminal == :complete
      assert reduction.usage_source == :buffered
      assert reduction.response_id == "chatcmpl-1"
      assert reduction.context == @context
      assert Enum.map(Reduction.chunks(reduction), & &1.type) == [:content, :meta]
    end
  end

  describe "Meta Llama bodies" do
    test "every body gives the reference result with every option form" do
      for body <- llama_bodies(), opts <- llama_options() do
        assert_same(
          outcome(fn -> Llama.parse_response(body, opts) end),
          outcome(fn -> OldLlama.parse_response(body, opts) end),
          {:llama, opts, body}
        )

        assert_same(
          outcome(fn -> AmazonBedrock.Meta.parse_response(body, opts) end),
          outcome(fn -> OldLlama.bedrock_meta_parse_response(body, opts) end),
          {:bedrock_meta, opts, body}
        )
      end
    end

    test "the reduction value carries the decoded body" do
      body = %{
        "generation" => "Hi",
        "prompt_token_count" => 3,
        "generation_token_count" => 1,
        "stop_reason" => "length"
      }

      {:ok, reduction} = LlamaBuilder.from_buffered(body, "m", model: "m")

      assert reduction.source == :buffered
      assert reduction.finish_reason.raw == "length"
      assert reduction.finish_reason.carried == :length
      assert reduction.usage.total_tokens == 4
      assert reduction.response_id =~ ~r/^llama-\d+-\d+$/
      assert Enum.map(Reduction.chunks(reduction), & &1.type) == [:content, :meta]
    end
  end

  describe "streamed values" do
    test "project through the default builder" do
      model = LLMDB.Model.new!(%{provider: :amazon_bedrock, id: "openai.gpt-oss-20b-1:0"})
      assert ReqLLM.Provider.ResponseBuilder.for_model(model) == DefaultBuilder

      llama = LLMDB.Model.new!(%{provider: :amazon_bedrock, id: "meta.llama3-70b"})
      assert ReqLLM.Provider.ResponseBuilder.for_model(llama) == DefaultBuilder

      for {chunks, metadata} <- stream_cases(), builder <- [OpenAIBuilder, LlamaBuilder] do
        assert_stream_same(builder, chunks, metadata, model)
      end
    end
  end

  describe "recorded fixtures" do
    test "every Bedrock OpenAI-format and Llama fixture gives the reference result" do
      counts =
        "test/support/fixtures/amazon_bedrock/**/*.json"
        |> Path.wildcard()
        |> Enum.reduce(%{}, fn path, counts ->
          Map.update(counts, compare_fixture(path), 1, &(&1 + 1))
        end)

      assert Map.get(counts, {:openai, :buffered}, 0) > 0
      assert Map.get(counts, {:openai, :stream}, 0) > 0
      assert Map.get(counts, {:llama, :buffered}, 0) > 0
      assert Map.get(counts, :undecodable, 0) == 0
    end
  end

  defp openai_options do
    tools = [ReqLLM.Tool.new!(name: "lookup", description: "d", callback: fn _ -> {:ok, 1} end)]

    [
      [],
      [model: "openai.gpt-oss-120b-1:0"],
      [model: "openai.gpt-oss-120b-1:0", context: @context, operation: :chat, tools: tools],
      [model: "openai.gpt-oss-120b-1:0", context: @context, operation: :object],
      [operation: :object, json_repair: false],
      %{model: "openai.gpt-oss-120b-1:0", context: @context, operation: :object},
      %{operation: :chat}
    ]
  end

  defp llama_options do
    [[], [model: "meta.llama3-70b"], %{model: "meta.llama3-70b", context: @context}, %{}]
  end

  defp openai_body(message, finish_reason, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "chatcmpl-1",
        "object" => "chat.completion",
        "created" => 1_762_103_642,
        "model" => "openai.gpt-oss-20b-1:0",
        "choices" => [%{"index" => 0, "message" => message, "finish_reason" => finish_reason}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
      },
      extra
    )
  end

  defp openai_tool(name, args, id \\ "call_1"),
    do: %{"id" => id, "type" => "function", "function" => %{"name" => name, "arguments" => args}}

  defp openai_bodies do
    text = %{"role" => "assistant", "content" => "Hello"}
    object_args = ~s({"name":"Ada","age":36})

    [
      openai_body(text, "stop"),
      openai_body(
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [openai_tool("lookup", ~s({"q":"x"}))]
        },
        "tool_calls"
      ),
      openai_body(
        %{
          "role" => "assistant",
          "content" => "Calling",
          "tool_calls" => [
            openai_tool("lookup", ~s({"q":"x"}), "call_a"),
            openai_tool("structured_output", object_args, "call_b")
          ]
        },
        "tool_calls"
      ),
      openai_body(
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [openai_tool("structured_output", object_args)]
        },
        "tool_calls"
      ),
      openai_body(
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [openai_tool("structured_output", ~s({"name":"Ada",}))]
        },
        "stop"
      ),
      openai_body(
        %{
          "role" => "assistant",
          "content" => "Answer",
          "reasoning_content" => "Thinking",
          "reasoning" => "More"
        },
        "stop"
      ),
      openai_body(text, "length"),
      openai_body(text, "content_filter"),
      openai_body(text, "something_new"),
      openai_body(text, nil),
      Map.update!(openai_body(text, "stop"), "choices", fn [choice] ->
        [Map.delete(choice, "finish_reason")]
      end),
      Map.delete(openai_body(text, "stop"), "usage"),
      Map.put(openai_body(text, "stop"), "usage", nil),
      Map.put(openai_body(text, "stop"), "usage", %{
        "prompt_tokens" => 7,
        "completion_tokens" => 2,
        "prompt_tokens_details" => %{"cached_tokens" => 4}
      }),
      Map.put(openai_body(text, "stop"), "usage", %{"total_tokens" => 3}),
      Map.put(openai_body(text, "stop"), "usage", %{
        "prompt_tokens" => "7",
        "completion_tokens" => 2
      }),
      openai_body(%{"role" => "assistant", "content" => ""}, "stop"),
      openai_body(%{"role" => "assistant", "content" => nil}, "stop"),
      openai_body(
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "x"}]},
        "stop"
      ),
      openai_body(%{"role" => "assistant", "content" => "Hi", "tool_calls" => []}, "stop"),
      openai_body(%{"role" => "assistant", "content" => "Hi", "tool_calls" => nil}, "stop"),
      openai_body(
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [%{"function" => %{"name" => "lookup"}}]
        },
        "tool_calls"
      ),
      openai_body(
        %{"role" => "assistant", "content" => nil, "tool_calls" => [%{"id" => "call_x"}]},
        "tool_calls"
      ),
      openai_body(
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [openai_tool("lookup", %{"q" => "x"})]
        },
        "tool_calls"
      ),
      openai_body(%{"role" => "user", "content" => "Hi"}, "stop"),
      openai_body(%{"role" => "tool", "content" => "Hi"}, "stop"),
      openai_body(%{"role" => "system", "content" => "Hi"}, "stop"),
      openai_body(%{"role" => "robot", "content" => "Hi"}, "stop"),
      openai_body(%{"content" => "Hi"}, "stop"),
      openai_body(%{"role" => "assistant"}, "stop"),
      openai_body(text, "stop", %{"service_tier" => "default", "system_fingerprint" => "fp"}),
      Map.drop(openai_body(text, "stop"), ["id", "model"]),
      Map.put(openai_body(text, "stop"), "id", nil),
      %{"error" => %{"message" => "bad request", "code" => 400}},
      %{"choices" => []},
      %{"choices" => nil},
      %{"choices" => [%{"index" => 0}]},
      %{"choices" => [%{"index" => 0, "message" => nil}]},
      %{"choices" => ["not a map"]},
      %{}
    ]
  end

  defp llama_bodies do
    base = %{
      "generation" => "Hello there",
      "prompt_token_count" => 12,
      "generation_token_count" => 3,
      "stop_reason" => "stop"
    }

    [
      base,
      Map.put(base, "stop_reason", "length"),
      Map.put(base, "stop_reason", "content_filter"),
      Map.put(base, "stop_reason", "something_new"),
      Map.put(base, "stop_reason", nil),
      Map.delete(base, "stop_reason"),
      Map.put(base, "generation", ""),
      Map.put(base, "generation", nil),
      Map.delete(base, "generation"),
      Map.delete(base, "prompt_token_count"),
      Map.put(base, "generation_token_count", "3"),
      Map.put(base, "amazon-bedrock-invocationMetrics", %{"inputTokenCount" => 12}),
      %{
        "generation" => "",
        "stop_reason" => nil,
        "amazon-bedrock-guardrailAction" => "INTERVENED",
        "amazon-bedrock-trace" => %{"guardrail" => %{}}
      },
      Map.put(base, "amazon-bedrock-guardrailAction", "NONE"),
      %{"error" => "bad request"},
      %{}
    ]
  end

  defp stream_cases do
    usage = %{input_tokens: 3, output_tokens: 2, total_tokens: 5, cached_tokens: 0}

    [
      {[], %{}},
      {[StreamChunk.text("Hel"), StreamChunk.text("lo")], %{finish_reason: :stop, usage: usage}},
      {[StreamChunk.thinking("Think"), StreamChunk.text("Hi")], %{finish_reason: :stop}},
      {[
         StreamChunk.tool_call("lookup", %{}, %{id: "call_1", index: 0, start: true}),
         StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: ~s({"q":"x"})}}),
         StreamChunk.meta(%{finish_reason: :tool_calls, terminal?: true})
       ], %{finish_reason: :tool_calls}},
      {[StreamChunk.text("Hi"), StreamChunk.meta(%{finish_reason: :content_filter})],
       %{finish_reason: :content_filter}}
    ]
  end

  defp assert_stream_same(builder, chunks, metadata, model) do
    reduction =
      [source: :stream, model: model, context: @context]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    assert_same(
      outcome(fn -> builder.to_response(reduction, []) end),
      outcome(fn ->
        DefaultBuilder.build_response(chunks, metadata, context: @context, model: model)
      end),
      {builder, :stream, model.id}
    )
  end

  defp compare_fixture(path) do
    with {:ok, transcript} <- VCR.load(path),
         kind when kind != :other <- protocol(transcript) do
      if Transcript.streaming?(transcript) do
        compare_stream_fixture(kind, transcript)
      else
        compare_buffered_fixture(kind, transcript)
      end
    else
      _other -> :skipped
    end
  end

  defp compare_buffered_fixture(kind, transcript) do
    case VCR.replay_response_body(transcript) do
      body when is_map(body) and kind == :openai ->
        for opts <- fixture_options(transcript) do
          assert_same(
            outcome(fn -> AmazonBedrock.OpenAI.parse_response(body, opts) end),
            outcome(fn -> OldBedrockOpenAI.parse_response(body, opts) end),
            {:openai_fixture, opts}
          )
        end

        {:openai, :buffered}

      body when is_map(body) ->
        for opts <- fixture_options(transcript) do
          assert_same(
            outcome(fn -> AmazonBedrock.Meta.parse_response(body, opts) end),
            outcome(fn -> OldLlama.bedrock_meta_parse_response(body, opts) end),
            {:llama_fixture, opts}
          )

          assert_same(
            outcome(fn -> Llama.parse_response(body, opts) end),
            outcome(fn -> OldLlama.parse_response(body, opts) end),
            {:llama_fixture_direct, opts}
          )
        end

        {:llama, :buffered}

      _body ->
        :skipped
    end
  end

  defp compare_stream_fixture(kind, transcript) do
    model = fixture_model(transcript)

    case replay_stream(transcript, model) do
      {:ok, chunks, metadata} ->
        builder = if kind == :openai, do: OpenAIBuilder, else: LlamaBuilder
        assert ReqLLM.Provider.ResponseBuilder.for_model(model) == DefaultBuilder
        assert_stream_same(builder, chunks, metadata, model)
        {kind, :stream}

      :error ->
        :undecodable
    end
  end

  defp fixture_options(%Transcript{} = transcript) do
    model_id = fixture_model(transcript).id

    [
      [model: model_id, context: @context, operation: :chat],
      %{model: model_id, context: @context, operation: :object},
      []
    ]
  end

  defp protocol(%Transcript{} = transcript) do
    path = transcript |> request_url() |> URI.parse() |> Map.get(:path) || ""

    cond do
      String.ends_with?(path, "/chat/completions") -> :openai
      String.match?(path, ~r{^/model/[^/]*openai\.[^/]+/invoke}) -> :openai
      String.match?(path, ~r{^/model/[^/]*meta\.llama[^/]+/invoke}) -> :llama
      true -> :other
    end
  end

  defp request_url(%Transcript{request: request}),
    do: to_string(Map.get(request, "url") || Map.get(request, :url) || "")

  defp sse?(%Transcript{} = transcript),
    do: transcript |> request_url() |> String.ends_with?("/chat/completions")

  defp fixture_model(%Transcript{model_spec: spec}) do
    case ReqLLM.model(spec) do
      {:ok, model} ->
        model

      _error ->
        LLMDB.Model.new!(%{
          provider: :amazon_bedrock,
          id: String.replace_prefix(spec, "amazon_bedrock:", "")
        })
    end
  end

  defp replay_stream(transcript, model) do
    parser_opts =
      if sse?(transcript),
        do: [protocol_parser: &ReqLLM.Provider.parse_stream_protocol/2],
        else: []

    {:ok, server} =
      StreamServer.start_link([provider_mod: AmazonBedrock, model: model] ++ parser_opts)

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

      binary =~ ~r/^llama-\d+-\d+$/ ->
        {:generated, "llama-"}

      true ->
        binary
    end
  end

  defp normalize(OldBedrockOpenAI), do: AmazonBedrock.OpenAI
  defp normalize(OldLlama), do: Llama
  defp normalize(value), do: value
end

defmodule Mix.Tasks.ReqLlm.GenTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.Gen
  alias ReqLLM.{Context, Generation, Response, StreamChunk, StreamResponse}
  alias ReqLLM.StreamResponse.MetadataHandle

  @model "openai:gpt-4o-mini"
  @usage %{input_tokens: 5, output_tokens: 3, reasoning_tokens: 1, total_cost: 0.000008}

  setup do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
  end

  test "debug mode reads each text chunk once and closes the metadata handle" do
    stream = stream([StreamChunk.thinking("plan"), StreamChunk.text("a"), StreamChunk.text("b")])
    output = run(["reply", "--log-level", "debug"], {:ok, stream})

    assert_received {fun, [@model, "reply", []]}
    assert fun == (&Generation.stream_text/3)
    assert output =~ "plan"
    assert output =~ "ab"
    assert output =~ "Characters: 2"
    assert output =~ "Reasoning tokens: 1"
    assert output =~ "Chunks received: 3"
    assert_received :started
    refute_received :started
    refute Process.alive?(stream.metadata_handle)
  end

  test "the default JSON mode prints one final object from fragmented text" do
    stream = stream([StreamChunk.text(~s({"name":)), StreamChunk.text(~s("Paris"}))])
    output = run(["city", "--json", "-l", "warning"], {:ok, stream})

    assert_received {fun, [@model, "city", schema, []]}
    assert fun == (&Generation.stream_object/4)
    assert schema[:name][:required]
    assert Jason.decode!(output) == %{"name" => "Paris"}
    assert_received :started
    refute_received :started
    refute Process.alive?(stream.metadata_handle)
  end

  test "a stream error cannot produce a successful object" do
    stream = stream([StreamChunk.text("{}")], %{error: :truncated})
    output = run(["city", "--json"], {:ok, stream}, :error)
    assert output =~ "truncated"
    refute output =~ "{}"
    refute Process.alive?(stream.metadata_handle)
  end

  test "warning mode prints only visible text even if the model sends reasoning" do
    chunks = [StreamChunk.thinking("private"), StreamChunk.text("hello"), StreamChunk.meta(%{})]
    assert run(["hello", "-l", "warning"], {:ok, stream(chunks)}) == "hello\n"
  end

  test "non-streaming text forwards model options and prints usage exactly once" do
    output =
      run(
        ~w(hello --no-stream -s brief --max-tokens 16 -t 0.25 --reasoning-effort high),
        {:ok, response()}
      )

    assert_received {fun, [@model, "hello", opts]}
    assert fun == (&Generation.generate_text/3)
    assert opts[:system] == "brief"
    assert opts[:temperature] == 0.25
    assert opts[:max_tokens] == 16
    assert opts[:provider_options] == [reasoning_effort: :high]
    assert output =~ "5→3 tokens (1 reasoning) • ~$0.000008"
    assert length(Regex.scan(~r/hello world/, output)) == 1
  end

  test "missing usage data does not hide a completion or invent a cost" do
    partial = %{response() | usage: %{input_tokens: 2, output_tokens: 1, total_cost: nil}}
    output = run(~w(reply --no-stream), {:ok, partial})
    assert output =~ "2→1 tokens"
    refute output =~ "$"

    output = run(~w(reply --no-stream -l debug), {:ok, %{partial | usage: nil}})
    assert output =~ "Words: 2"
    assert output =~ "Estimated tokens: 2"
    refute output =~ "Cost:"
  end

  test "object generation passes inline schema requirements and reports nested fields" do
    schema = ~S"""
    {"type":"object","properties":{
      "score":{"type":"integer","minimum":1,"description":"Rank"},
      "tags":{"type":"array","items":{"type":"string"}}
    },"required":["score"]}
    """

    object = %{"score" => 2, "tags" => ["a", "b"]}

    output =
      run(
        ~w(rank --no-stream --json -l debug --schema) ++ [schema],
        {:ok, %{response() | object: object}}
      )

    assert_received {fun, [@model, "rank", fields, []]}
    assert fun == (&Generation.generate_object/4)
    assert fields[:score][:type] == :pos_integer
    assert fields[:score][:required]
    assert fields[:score][:doc] == "Rank"
    assert fields[:tags][:type] == {:list, :string}
    refute fields[:tags][:required]
    assert output =~ "Field count: 2"
    assert output =~ "Total tokens: 8"
    assert output =~ "Estimated cost:"
  end

  @tag :tmp_dir
  test "schema files preserve type, requirement and description", %{tmp_dir: dir} do
    path = Path.join(dir, "schema.json")
    File.write!(path, ~s({"ids":{"type":"list:integer","required":true,"doc":"IDs"}}))
    result = %{response() | object: %{"ids" => [1, 2]}}
    output = run(~w(ids --json --no-stream -l warning --schema) ++ [path], {:ok, result})
    assert Jason.decode!(output) == result.object
    assert_received {_, [_, "ids", fields, []]}
    assert fields[:ids][:type] == {:list, :integer}
    assert fields[:ids][:required]
    assert fields[:ids][:doc] == "IDs"
  end

  test "bad schema input produces a warning and falls back to the default schema" do
    for schema <- ["{", "[]", "unknown-name"] do
      output = run(["name", "--json", "--schema", schema], {:error, :offline}, :error)
      assert_received {_, [_, "name", fields, []]}
      assert fields[:name][:required]
      assert output =~ "Falling back to default schema"
    end
  end

  test "a tool call can supply the final object while invalid output fails" do
    stream = stream([StreamChunk.tool_call("structured_output", %{"city" => "Lyon"})])
    output = run(~w(city --json --schema address -l debug), {:ok, stream})
    assert_received {_, [_, "city", schema, []]}
    assert schema[:city][:required]
    assert output =~ ~s("city": "Lyon")
    assert output =~ "Chunks received: 1"

    invalid = stream([StreamChunk.text("not an object")])
    assert run(~w(city --json), {:ok, invalid}, :error) =~ "missing_object"
  end

  test "invalid arguments stop before generation" do
    invoke = fn _, _ -> flunk("generation must not run") end

    assert capture_io(fn -> assert Gen.execute([], invoke) == :error end) =~ "Prompt is required"

    assert capture_io(fn -> assert Gen.execute(~w(test --model invalid), invoke) == :error end) =~
             "Invalid model specification"
  end

  test "provider errors identify the setting or model the operator can correct" do
    output = run(["test"], {:error, RuntimeError.exception("API key missing")}, :error)
    assert output =~ "OPENAI_API_KEY"

    output = run(~w(test --reasoning-effort invalid), {:error, :not_found}, :error)
    assert output =~ "Invalid reasoning effort"
    assert output =~ "Model not found"
    assert output =~ "Available openai models"
  end

  defp response do
    %Response{
      id: "test",
      model: @model,
      message: Context.assistant("hello world"),
      context: Context.new([]),
      usage: @usage
    }
  end

  defp run(args, result, expected \\ :ok) do
    invoke = fn fun, arguments ->
      send(self(), {fun, arguments})
      result
    end

    capture_io(fn ->
      assert Gen.execute(["--model", @model | args], invoke) == expected
    end)
  end

  defp stream(chunks, metadata \\ %{usage: @usage, finish_reason: :stop}) do
    {:ok, handle} = MetadataHandle.start_link(fn -> metadata end)
    on_exit(fn -> MetadataHandle.stop(handle) end)

    %StreamResponse{
      stream:
        Stream.transform(
          chunks,
          fn -> send(self(), :started) end,
          fn chunk, acc -> {[chunk], acc} end,
          fn _ -> :ok end
        ),
      metadata_handle: handle,
      cancel: fn -> :ok end,
      model: ReqLLM.model!(@model),
      context: Context.new([])
    }
  end
end

defmodule ReqLLM.Generation.CommandTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  alias ReqLLM.Generation.Command

  setup do
    ReqLLM.TestSupport.ApplicationConfig.put_env(warn_unverified_models: false)
    ReqLLM.Test.ProviderRegistration.register_provider(ReqLLM.Test.GenProvider)
  end

  test "argument parsing keeps the first prompt, typed values and log level" do
    assert {["A B", "C"], opts, :debug} =
             Command.parse([
               "A B",
               "C" | ~w(-s translate -t 0.3 --max-tokens 12 --stream -l debug)
             ])

    assert opts[:system] == "translate"
    assert opts[:temperature] == 0.3
    assert opts[:max_tokens] == 12
    assert opts[:stream]
    assert {[], _, :info} = Command.parse(~w(-l unknown))
  end

  test "invalid inputs return an error to the caller without starting a request" do
    for {args, reason} <- [
          {[], "Prompt is required"},
          {~w(Hi -m absent_provider:m), "Invalid model specification"},
          {~w(Hi -m gen_test:no-key --no-stream), "export GEN_TEST_API_KEY=your-api-key"},
          {~w(Hi -m gen_test:missing --no-stream), "Model not found"},
          {~w(Hi -m gen_test:unavailable --no-stream), "unavailable"}
        ] do
      assert output(args, :error) =~ reason
    end
  end

  test "text output distinguishes token accounting from streamed reasoning" do
    args = ~w(Hi -m gen_test:echo --max-tokens 3 --no-stream)
    assert output(args ++ ~w(-l warning)) == "echo/3: Hi\n"
    assert output(args) =~ "9→4 tokens (2 reasoning)"
    verbose = output(args ++ ~w(-l debug --reasoning-effort bad))

    for detail <- [
          "Invalid reasoning effort",
          "Characters: 10",
          "Words: 2",
          "Reasoning tokens: 2",
          "Total tokens: 13"
        ],
        do: assert(verbose =~ detail)

    refute verbose =~ "Cost:"
    stream = output(~w(Hi -m gen_test:echo --stream -l info))
    assert stream =~ "hidden"
    assert stream =~ "first second"
    assert stream =~ "Reasoning: 1 tokens"
    debug = output(~w(Hi -m gen_test:echo --stream -l debug --reasoning-effort low))
    assert debug =~ "Estimated tokens:"
    assert debug =~ "Chunks received: 4"
    refute debug =~ "Invalid reasoning effort"
  end

  test "JSON streams print one complete object or report a missing structured result" do
    assert Jason.decode!(output(~w(Ada -m gen_test:json --json --stream -l warning))) == %{
             "name" => "Ada"
           }

    assert output(~w(Ada -m gen_test:echo --json --stream -l warning), :error) =~
             "No structured object"
  end

  @tag :tmp_dir
  test "object generation accepts inline and file schemas and reports invalid formats", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "object.json")

    File.write!(
      path,
      Jason.encode!(%{
        type: "object",
        properties: %{
          name: %{type: "string", description: "User"},
          tags: %{type: "array", items: %{type: "string"}}
        },
        required: ["name"]
      })
    )

    args = ~w(Ada -m gen_test:echo --json --no-stream)

    for schema <- [path, "person", ~s({"name":{"type":"string","required":true}})] do
      assert Jason.decode!(output(args ++ ["-l", "warning", "--schema", schema])) == %{
               "name" => "Ada"
             }
    end

    for {schema, reason} <- [
          {"absent", "unknown_schema_name"},
          {"[]", "invalid_schema_format"},
          {__ENV__.file, "unsupported_format"}
        ] do
      result = output(args ++ ["--schema", schema, "-l", "debug"])
      assert result =~ reason
      assert result =~ "Field count: 1"
      assert result =~ ~s("name": "Ada")
    end
  end

  defp output(args, expected \\ :ok) do
    {prompts, opts, level} = Command.parse(args)

    capture_io(fn ->
      result = Command.execute(prompts, opts, level)
      assert if(result == :error, do: :error, else: :ok) == expected
    end)
  end
end

defmodule Mix.Tasks.ReqLlm.GenTest do
  use ExUnit.Case, async: true

  test "requires a prompt before generation" do
    assert {"Error: Prompt is required\n", 1} = generate([])
  end

  test "reports an unknown provider and exits with a failure" do
    assert {output, 1} = generate(~w(Hello --model absent_provider:bad))
    assert output =~ "Error: Invalid model specification 'absent_provider:bad'"
    assert output =~ "Details: :unknown_provider"
  end

  test "passes the chosen model, token limit and prompt to the buffered provider" do
    assert {"echo/14: Hello there\n", 0} =
             generate([
               "Hello there" | ~w(-m gen_test:echo --no-stream --max-tokens 14 -l warning)
             ])
  end

  test "streams text by default and suppresses reasoning at the warning level" do
    assert {"first second\n", 0} = generate(~w(Hello --log-level warning))
  end

  test "writes only the JSON object in quiet buffered mode" do
    assert {output, 0} = generate(~w(Alex --json --no-stream --log-level warning))
    assert Jason.decode!(output) == %{"name" => "Alex"}
  end

  defp generate(args) do
    paths = Path.join(Mix.Project.build_path(), "lib/*/ebin")
    runner = Path.expand("../../support/gen_command.exs", __DIR__)

    System.cmd("elixir", ["--erl", "+S 2:2", "-pa", paths, runner | args], stderr_to_stdout: true)
  end
end

defmodule Mix.Tasks.Test.LivebooksTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Test.Livebooks

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)

    dir = Path.join(System.tmp_dir!(), "livebooks_task_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, dir: dir}
  end

  defp write_livebook!(dir, name, blocks) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))

    content =
      Enum.map_join(blocks, "\n", fn
        {:elixir, code} -> "```elixir\n#{code}\n```\n"
        {:text, text} -> text <> "\n"
      end)

    File.write!(path, "# Notebook\n\n" <> content)
    path
  end

  defp messages do
    receive do
      {:mix_shell, level, [message]} -> [{level, message} | messages()]
    after
      0 -> []
    end
  end

  defp lines(messages, level) do
    for {^level, message} <- messages, do: message
  end

  test "syntax-checks every livebook below the path and reports each broken one", %{dir: dir} do
    good =
      write_livebook!(dir, "a_good.livemd", [
        {:elixir, "Mix.install([])"},
        {:text, "Some prose"},
        {:elixir, "x = 1\nx + 1"}
      ])

    broken = write_livebook!(dir, "nested/b_broken.livemd", [{:elixir, "x = )"}])
    write_livebook!(dir, "ignored.md", [{:elixir, "x = )"}])

    assert_raise Mix.Error, "Livebook validation failed", fn ->
      Livebooks.run(["--path", dir])
    end

    output = messages()
    info = lines(output, :info)
    errors = lines(output, :error)

    assert "Testing 2 livebook(s)...\n" in info
    assert "Testing: #{good}" in info
    assert "Testing: #{broken}" in info
    assert "Results: 1 passed, 1 failed" in info
    assert "\nFailed livebooks:" in errors

    relative = Path.relative_to_cwd(broken)

    assert ~s[  - #{broken}: #{relative}:1:5: "unexpected token: " ")"] in errors
    refute "\nAll livebooks passed!" in info
  end

  test "skip markers and prose-only livebooks pass with verbose details", %{dir: dir} do
    write_livebook!(dir, "skips.livemd", [
      {:elixir, "# test:skip\nx = )"},
      {:elixir, "#test:skip\nKino.render("},
      {:elixir, "IO.puts(:ok)"}
    ])

    write_livebook!(dir, "prose.livemd", [{:text, "No code here"}])

    assert Livebooks.run(["--path", dir, "--verbose"]) == :ok

    info = lines(messages(), :info)

    assert "  Found 0 Elixir code block(s)" in info
    assert "  ⚠️  No Elixir code blocks found" in info
    assert "  Found 1 Elixir code block(s)" in info
    assert "  Validating combined script syntax..." in info
    assert "Results: 2 passed, 0 failed" in info
    assert "\nAll livebooks passed!" in info
  end

  test "reports a path without livebooks", %{dir: dir} do
    assert Livebooks.run(["--path", dir]) == :ok
    info = lines(messages(), :info)
    assert "No livebooks found in #{dir}" in info
    refute "\nAll livebooks passed!" in info
    refute "Results: 0 passed, 0 failed" in info
  end

  test "execute mode runs the combined script and reports a non-zero exit", %{dir: dir} do
    write_livebook!(dir, "a_runs.livemd", [
      {:elixir, "value = 40"},
      {:elixir, "if value + 2 != 42, do: System.halt(9)"}
    ])

    write_livebook!(dir, "b_fails.livemd", [{:elixir, "IO.puts(\"boom\")\nSystem.halt(3)"}])

    assert_raise Mix.Error, "Livebook validation failed", fn ->
      Livebooks.run(["--path", dir, "--execute", "--verbose"])
    end

    output = messages()
    info = lines(output, :info)
    errors = lines(output, :error)

    assert Enum.count(info, &(&1 == "  Executing combined script...")) == 2
    assert "Results: 1 passed, 1 failed" in info
    assert "  ✗ Failed: Exit code 3: boom\n" in errors
    assert "  - #{Path.join(dir, "b_fails.livemd")}: Exit code 3: boom\n" in errors
  end
end

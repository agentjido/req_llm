defmodule Mix.Tasks.ReqLlm.ProviderDriftTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ProviderDrift
  alias ReqLLM.Test.Helpers

  setup do
    previous_limit = System.get_env("REQ_LLM_DRIFT_MAX_TOKENS")

    on_exit(fn ->
      restore_env("REQ_LLM_DRIFT_MAX_TOKENS", previous_limit)
      Mix.Task.reenable("req_llm.provider_drift")
    end)

    :ok
  end

  test "dry run writes deterministic sanitized reports" do
    output_dir =
      Path.join(System.tmp_dir!(), "provider_drift_task_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(output_dir) end)

    output =
      capture_io(fn ->
        ProviderDrift.run(["--dry-run", "--output-dir", output_dir])
      end)

    report =
      output_dir
      |> Path.join("provider-drift-report.json")
      |> File.read!()
      |> Jason.decode!()

    assert output =~ "4 planned"
    assert report["mode"] == "dry_run"
    assert report["summary"]["planned"] == 4
    assert File.exists?(Path.join(output_dir, "provider-drift-report.md"))
    refute Jason.encode!(report) =~ "response_body"
  end

  test "provider selection is explicit and rejects unknown values" do
    output_dir =
      Path.join(System.tmp_dir!(), "provider_drift_empty_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(output_dir) end)

    assert_raise Mix.Error, ~r/No provider drift anchors match/, fn ->
      capture_io(fn ->
        ProviderDrift.run([
          "--dry-run",
          "--provider",
          "unknown",
          "--output-dir",
          output_dir
        ])
      end)
    end
  end

  test "drift token cap is opt-in and never increases a scenario budget" do
    System.put_env("REQ_LLM_DRIFT_MAX_TOKENS", "32")

    assert Helpers.fixture_opts("basic", max_tokens: 50)[:max_tokens] == 32
    assert Helpers.fixture_opts("basic", max_tokens: 16)[:max_tokens] == 16

    System.delete_env("REQ_LLM_DRIFT_MAX_TOKENS")
    assert Helpers.fixture_opts("basic", max_tokens: 50)[:max_tokens] == 50
  end

  test "workflow is scheduled and manual without pull-request secrets or write permissions" do
    workflow = File.read!(".github/workflows/provider-drift.yml")

    assert workflow =~ "workflow_dispatch:"
    assert workflow =~ "schedule:"
    assert workflow =~ "contents: read"
    assert workflow =~ "timeout-minutes: 15"
    refute workflow =~ "pull_request:"
    refute workflow =~ "contents: write"
  end

  test "rejects positional and unknown arguments" do
    assert_raise Mix.Error, ~s(Invalid provider drift arguments: ["openai"]), fn ->
      ProviderDrift.run(["--dry-run", "openai"])
    end

    assert_raise Mix.Error, ~s(Invalid provider drift arguments: [{"--live", nil}]), fn ->
      ProviderDrift.run(["--live"])
    end
  end

  test "a blank provider selection plans every anchor" do
    output_dir = tmp_dir!("provider_drift_blank")

    output =
      capture_io(fn ->
        ProviderDrift.run(["--dry-run", "--provider", " , ", "--output-dir", output_dir])
      end)

    assert output =~ "4 planned"
  end

  test "GitHub run metadata labels the report and is appended to the step summary" do
    output_dir = tmp_dir!("provider_drift_github")
    summary_path = Path.join(output_dir, "step-summary.md")
    File.mkdir_p!(output_dir)
    File.write!(summary_path, "previous step\n")

    with_env(
      %{
        "GITHUB_WORKFLOW" => "Provider drift",
        "GITHUB_RUN_ID" => "9001",
        "GITHUB_RUN_ATTEMPT" => "2",
        "GITHUB_SHA" => "abc123",
        "GITHUB_STEP_SUMMARY" => summary_path
      },
      fn ->
        output =
          capture_io(fn -> ProviderDrift.run(["--dry-run", "--output-dir", output_dir]) end)

        report = read_report!(output_dir)

        assert report["correlation"] == %{
                 "workflow" => "Provider drift",
                 "run_id" => "9001",
                 "run_attempt" => "2",
                 "sha" => "abc123"
               }

        summary = File.read!(summary_path)

        assert String.starts_with?(
                 summary,
                 "previous step\n## ReqLLM provider drift verification"
               )

        assert String.ends_with?(
                 output,
                 "Reports: #{output_dir}/provider-drift-report.json, #{output_dir}/provider-drift-report.md\n"
               )
      end
    )
  end

  test "local runs outside a Git checkout record local correlation and an unknown revision" do
    output_dir = tmp_dir!("provider_drift_local")
    work_dir = tmp_dir!("provider_drift_cwd")
    File.mkdir_p!(work_dir)

    with_env(
      %{
        "GITHUB_WORKFLOW" => "",
        "GITHUB_RUN_ID" => nil,
        "GITHUB_RUN_ATTEMPT" => nil,
        "GITHUB_SHA" => nil,
        "GITHUB_STEP_SUMMARY" => "",
        "GIT_DIR" => nil,
        "GIT_CEILING_DIRECTORIES" => System.tmp_dir!()
      },
      fn ->
        File.cd!(work_dir, fn ->
          capture_io(fn -> ProviderDrift.run(["--dry-run", "--output-dir", output_dir]) end)
        end)
      end
    )

    assert read_report!(output_dir)["correlation"] == %{
             "workflow" => "local",
             "run_id" => "local",
             "run_attempt" => "1",
             "sha" => "unknown"
           }
  end

  defp tmp_dir!(prefix) do
    dir = Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp read_report!(output_dir) do
    output_dir
    |> Path.join("provider-drift-report.json")
    |> File.read!()
    |> Jason.decode!()
  end

  defp with_env(values, fun) do
    previous = Map.new(values, fn {name, _value} -> {name, System.get_env(name)} end)
    Enum.each(values, fn {name, value} -> restore_env(name, value) end)

    try do
      fun.()
    after
      Enum.each(previous, fn {name, value} -> restore_env(name, value) end)
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end

defmodule ReqLLM.Compatibility.ProviderDriftTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Compatibility.{Evidence, ProviderDrift}

  @evidence %{
    "models" => %{
      "openai:gpt-4o-mini" => %{
        "surfaces" => %{"openai.responses" => %{"scenarios" => %{"basic" => %{}}}}
      }
    }
  }

  setup do
    config = ProviderDrift.load_config!()
    %{config: config}
  end

  test "loads a bounded anchor matrix backed by checked-in evidence", %{config: config} do
    assert config["schema_version"] == 1
    assert length(config["anchors"]) == 4
    assert config["limits"]["max_concurrency"] == 1
    assert config["limits"]["max_output_tokens_per_anchor"] == 64

    estimated = Enum.sum(Enum.map(config["anchors"], & &1["estimated_max_cost_usd"]))
    assert estimated <= config["limits"]["estimated_max_cost_usd"]
  end

  test "rejects anchors whose expected surface is not in compatibility evidence", %{
    config: config
  } do
    anchors =
      List.update_at(config["anchors"], 0, &Map.put(&1, "surface", "anthropic.unknown"))

    invalid = Map.put(config, "anchors", anchors)

    assert_raise ArgumentError, ~r/surface is not present/, fn ->
      ProviderDrift.validate_config!(invalid, Evidence.load!())
    end
  end

  test "rejects anchor cost estimates above the configured maximum", %{config: config} do
    limits = Map.put(config["limits"], "estimated_max_cost_usd", 0.001)
    invalid = Map.put(config, "limits", limits)

    assert_raise ArgumentError, ~r/estimated cost/, fn ->
      ProviderDrift.validate_config!(invalid, Evidence.load!())
    end
  end

  test "skips unavailable credentials without executing anchors", %{config: config} do
    executor = fn _anchor, _context -> flunk("executor should not run") end

    results =
      ProviderDrift.run(config, executor,
        env: %{},
        checked_at: ~U[2026-07-16 12:00:00Z]
      )

    assert Enum.all?(results, &(&1["status"] == "skipped"))
    assert Enum.all?(results, &is_nil(&1["failure_layer"]))
    assert Enum.all?(results, &(&1["missing_credentials"] != []))
  end

  test "dry runs validate every anchor without credentials or requests", %{config: config} do
    results =
      ProviderDrift.run(config, fn _anchor, _context -> flunk("executor should not run") end,
        env: %{},
        dry_run: true,
        checked_at: ~U[2026-07-16 12:00:00Z]
      )

    assert Enum.all?(results, &(&1["status"] == "planned"))
  end

  test "completed probes produce schema-compatible live evidence", %{config: config} do
    env = credential_env(config)

    executor = fn anchor, _context ->
      %{
        "status" => "pass",
        "surface" => anchor["expected_surface"],
        "fixtures" => [anchor["scenario"]],
        "failure_layer" => nil
      }
    end

    results =
      ProviderDrift.run(config, executor,
        env: env,
        checked_at: ~U[2026-07-16 12:00:00Z],
        correlation: %{"run_id" => "42", "run_attempt" => "2"}
      )

    report =
      ProviderDrift.report(config, results,
        checked_at: ~U[2026-07-16 12:00:00Z],
        correlation: %{"run_id" => "42", "run_attempt" => "2"}
      )

    assert report["summary"] == %{
             "total" => 4,
             "pass" => 4,
             "fail" => 0,
             "skipped" => 0,
             "planned" => 0,
             "estimated_max_cost_usd" => 0.025
           }

    assert report["evidence"]["schema_version"] == Evidence.schema_version()

    assert get_in(report, [
             "evidence",
             "models",
             "openai:gpt-4o-mini",
             "surfaces",
             "openai.responses",
             "scenarios",
             "basic",
             "observations",
             Access.at(0),
             "mode"
           ]) == "live_probe"

    assert Enum.all?(results, &String.starts_with?(&1["correlation_id"], "42-2-"))
  end

  test "a changed execution surface is a provider drift failure", %{config: config} do
    [openai_anchor] = Enum.filter(config["anchors"], &(&1["id"] == "openai-responses-basic"))

    scoped = Map.put(config, "anchors", [openai_anchor])
    scoped = put_in(scoped["limits"]["max_anchors"], 1)

    results =
      ProviderDrift.run(
        scoped,
        fn _anchor, _context ->
          %{
            "status" => "pass",
            "surface" => "openai.chat_completions",
            "fixtures" => ["basic"]
          }
        end,
        env: %{"OPENAI_API_KEY" => "available"},
        checked_at: ~U[2026-07-16 12:00:00Z]
      )

    assert [%{"status" => "fail", "failure_layer" => "provider_drift"} = result] = results
    assert result["remediation"] =~ "Observed surface changed"
  end

  test "reports contain sanitized metadata rather than provider payloads", %{config: config} do
    results =
      ProviderDrift.run(config, fn _anchor, _context -> flunk("executor should not run") end,
        env: %{},
        checked_at: ~U[2026-07-16 12:00:00Z]
      )

    report = ProviderDrift.report(config, results, checked_at: ~U[2026-07-16 12:00:00Z])
    encoded = Jason.encode!(report)

    refute encoded =~ "prompt"
    refute encoded =~ "response_body"
    refute encoded =~ "api_key"
    assert ProviderDrift.markdown(report) =~ "Configure repository secret(s)"
  end

  describe "load_config!/2" do
    setup do
      directory =
        Path.join(System.tmp_dir!(), "req-llm-drift-#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)
      %{directory: directory}
    end

    test "raises for missing and malformed config files", %{directory: directory} do
      invalid = Path.join(directory, "invalid.json")
      File.write!(invalid, "{")

      assert_raise ArgumentError, "cannot load provider drift config: :enoent", fn ->
        ProviderDrift.load_config!(Path.join(directory, "missing.json"), evidence: @evidence)
      end

      assert_raise ArgumentError, ~r/cannot load provider drift config: %Jason.DecodeError/, fn ->
        ProviderDrift.load_config!(invalid, evidence: @evidence)
      end
    end

    test "validates a config file against the supplied evidence", %{directory: directory} do
      path = Path.join(directory, "anchors.json")
      File.write!(path, Jason.encode!(drift_config()))

      assert ProviderDrift.load_config!(path, evidence: @evidence) == drift_config()
    end
  end

  describe "validate_config!/2" do
    test "rejects malformed top-level fields" do
      assert_invalid(
        %{drift_config() | "schema_version" => 2},
        "config schema_version must be 1, got: 2"
      )

      assert_invalid(%{drift_config() | "limits" => []}, "limits must be an object, got: []")

      assert_invalid(
        %{drift_config() | "anchors" => []},
        "anchors must be a non-empty list, got: []"
      )
    end

    test "rejects invalid and inconsistent limits" do
      assert_invalid(
        drift_config(limits: %{"max_anchors" => 0}),
        "limits.max_anchors must be a positive integer, got: 0"
      )

      assert_invalid(
        drift_config(limits: %{"estimated_max_cost_usd" => -1}),
        "limits.estimated_max_cost_usd must be a non-negative number, got: -1"
      )

      assert_invalid(
        drift_config(limits: %{"max_concurrency" => 3}),
        "limits.max_concurrency cannot exceed limits.max_anchors"
      )

      assert_invalid(
        drift_config(
          anchors: [
            drift_anchor(),
            drift_anchor(%{"id" => "second"}),
            drift_anchor(%{"id" => "third"})
          ]
        ),
        "anchor count 3 exceeds limits.max_anchors 2"
      )
    end

    test "rejects duplicate or blank anchor ids" do
      assert_invalid(
        drift_config(anchors: [drift_anchor(), drift_anchor()]),
        "anchor ids must be unique"
      )

      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"id" => ""})]),
        ~s(anchor.id must be a non-empty string, got: "")
      )
    end

    test "rejects invalid anchor fields" do
      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"operation" => "chat"})]),
        ~s(probe.operation must be one of text, embedding, image, speech, transcription, rerank, ocr, got: "chat")
      )

      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"max_output_tokens" => 65})]),
        "probe.max_output_tokens exceeds limits.max_output_tokens_per_anchor"
      )

      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"credential_env" => ["openai_api_key"]})]),
        ~s(probe.credential_env contains invalid name "openai_api_key")
      )

      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"credential_env" => [:OPENAI_API_KEY]})]),
        "probe.credential_env entries must be strings"
      )
    end

    test "rejects scenarios that do not fit the anchor or its recorded evidence" do
      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"scenario" => "embed_basic"})]),
        "probe.scenario operation does not match text"
      )

      assert_invalid(
        drift_config(
          anchors: [
            drift_anchor(%{"provider" => "anthropic", "scenario" => "astra_async_tools"})
          ]
        ),
        "probe.scenario does not apply to provider anthropic"
      )

      assert_invalid(
        drift_config(anchors: [drift_anchor(%{"scenario" => "usage"})]),
        "probe.scenario is not recorded on expected surface openai.responses"
      )
    end
  end

  describe "run/3 executor results" do
    test "fails anchors that return invalid data or an invalid status" do
      assert [%{"status" => "fail"} = invalid_data] = run_probe(fn _anchor, _context -> :ok end)
      assert invalid_data["failure_layer"] == "assertion"
      assert invalid_data["remediation"] == "Anchor returned invalid data"
      assert invalid_data["duration_ms"] == nil

      assert [invalid_status] = run_probe(fn _anchor, _context -> %{"status" => "maybe"} end)
      assert invalid_status["failure_layer"] == "assertion"
      assert invalid_status["remediation"] == "Anchor returned an invalid status"
    end

    test "gives each known failure layer a specific remediation" do
      remediations =
        Map.new(Evidence.failure_layers() -- ["assertion"], fn layer ->
          [result] =
            run_probe(fn _anchor, _context -> %{status: "fail", failure_layer: layer} end)

          assert result["failure_layer"] == layer
          {layer, result["remediation"]}
        end)

      assert remediations["resolution"] =~ "model ID"
      assert remediations["planning"] =~ "routing"
      assert remediations["encoding"] =~ "request translation"
      assert remediations["transport"] =~ "network"
      assert remediations["decoding"] =~ "response decoder"
      assert remediations["materialization"] =~ "response assembly"
      assert remediations["provider_drift"] =~ "API changes"
      assert remediations |> Map.values() |> Enum.uniq() |> length() == 7
    end

    test "maps unknown failure layers to assertion and keeps executor remediation" do
      [generic] =
        run_probe(fn _anchor, _context -> %{"status" => "fail", "failure_layer" => "cosmic"} end)

      [custom] =
        run_probe(fn _anchor, _context ->
          %{"status" => "fail", "failure_layer" => "decoding", "remediation" => "Pin the model"}
        end)

      assert generic["failure_layer"] == "assertion"
      assert generic["remediation"] == "Inspect the focused compatibility assertion"
      assert custom["remediation"] == "Pin the model"
    end

    @tag :capture_log
    test "reports crashed anchors as assertion failures" do
      Process.flag(:trap_exit, true)

      assert [result] = run_probe(fn _anchor, _context -> raise "probe crashed" end)
      assert result["failure_layer"] == "assertion"
      assert result["remediation"] == "Anchor process failed"
      assert result["correlation_id"] == "local-1-probe"
    end

    test "kills anchors that exceed the per-anchor timeout" do
      assert [result] = run_probe(fn _anchor, _context -> Process.sleep(5_000) end)
      assert result["status"] == "fail"
      assert result["failure_layer"] == "transport"
      assert result["remediation"] == "Anchor timed out"
    end
  end

  describe "report/3 and markdown/1" do
    test "records failed probes as sanitized evidence and defaults to the results' timestamp" do
      [result] =
        run_probe(fn _anchor, _context ->
          %{"status" => "fail", "failure_layer" => "decoding", "error" => "secret payload"}
        end)

      report = ProviderDrift.report(drift_config(), [result])

      assert report["generated_at"] == "2026-07-16T12:00:00Z"
      assert report["mode"] == "live_probe"

      assert [observation] =
               get_in(report, [
                 "evidence",
                 "models",
                 "openai:gpt-4o-mini",
                 "surfaces",
                 "openai.responses",
                 "scenarios",
                 "basic",
                 "observations"
               ])

      assert observation["failure_layer"] == "decoding"

      assert observation["error"] ==
               "Live provider probe failed at decoding; see the sanitized drift report"

      refute Jason.encode!(report) =~ "secret payload"
    end

    test "falls back to the current time without a parseable result timestamp" do
      before = DateTime.utc_now() |> DateTime.truncate(:second)

      for results <- [[], [%{"checked_at" => "not a time", "status" => "skipped"}]] do
        {:ok, generated_at, 0} =
          drift_config()
          |> ProviderDrift.report(Enum.map(results, &Map.put(&1, "estimated_max_cost_usd", 0)))
          |> Map.fetch!("generated_at")
          |> DateTime.from_iso8601()

        assert DateTime.compare(generated_at, before) != :lt
      end
    end

    test "escapes table cells and renders missing values and integer costs" do
      result = %{
        "provider" => "openai",
        "model" => "gpt|4o",
        "surface" => nil,
        "expected_surface" => nil,
        "scenario" => "basic",
        "status" => "skipped",
        "failure_layer" => nil,
        "remediation" => "line one\r\nline two",
        "estimated_max_cost_usd" => 1
      }

      report =
        ProviderDrift.report(drift_config(limits: %{"estimated_max_cost_usd" => 2}), [result],
          checked_at: ~U[2026-07-16 12:00:00Z],
          correlation: %{run_id: "7", run_attempt: "3"}
        )

      markdown = ProviderDrift.markdown(report)

      assert markdown =~ "- Correlation: `7/3`"
      assert markdown =~ "estimated maximum $1.000"
      assert markdown =~ "matrix maximum $2.000"
      assert markdown =~ "| openai | gpt\\|4o | — | basic | skipped | — | line one line two |"
    end
  end

  defp run_probe(executor) do
    ProviderDrift.run(drift_config(), executor,
      env: %{"OPENAI_API_KEY" => "available"},
      checked_at: ~U[2026-07-16 12:00:00Z]
    )
  end

  defp assert_invalid(config, message) do
    assert_raise ArgumentError, message, fn ->
      ProviderDrift.validate_config!(config, @evidence)
    end
  end

  defp drift_config(overrides \\ []) do
    %{
      "schema_version" => 1,
      "limits" =>
        Map.merge(
          %{
            "max_anchors" => 2,
            "max_concurrency" => 1,
            "timeout_seconds" => 1,
            "max_output_tokens_per_anchor" => 64,
            "estimated_max_cost_usd" => 0.01
          },
          Keyword.get(overrides, :limits, %{})
        ),
      "anchors" => Keyword.get(overrides, :anchors, [drift_anchor()])
    }
  end

  defp drift_anchor(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "probe",
        "provider" => "openai",
        "model" => "gpt-4o-mini",
        "operation" => "text",
        "surface" => "openai.responses",
        "scenario" => "basic",
        "credential_env" => ["OPENAI_API_KEY"],
        "max_output_tokens" => 64,
        "estimated_max_cost_usd" => 0.005
      },
      overrides
    )
  end

  defp credential_env(config) do
    config["anchors"]
    |> Enum.flat_map(& &1["credential_env"])
    |> Enum.uniq()
    |> Map.new(&{&1, "available"})
  end
end

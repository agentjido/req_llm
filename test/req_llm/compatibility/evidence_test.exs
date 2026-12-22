defmodule ReqLLM.Compatibility.EvidenceTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Compatibility.{Evidence, ScenarioCatalog, SupportReference}

  @checked_at "2026-07-01T00:00:00Z"
  @as_of ~U[2026-07-16 00:00:00Z]

  describe "migration" do
    test "versions legacy state without discarding observations or metadata" do
      legacy = %{
        "openai:gpt-4o-mini" => %{
          "source" => "legacy",
          "scenarios" => %{
            "basic" => %{
              "status" => "pass",
              "last_checked" => @checked_at,
              "mode" => "record",
              "fixtures" => ["basic"],
              "error" => nil,
              "attempt" => 3
            }
          }
        }
      }

      evidence =
        Evidence.migrate(legacy,
          surface_resolver: fn _model_spec, _operation, _fixtures -> "openai.responses" end
        )

      assert evidence["schema_version"] == 1
      assert evidence["generated_at"] == @checked_at

      assert %{
               "provider" => "openai",
               "model" => "gpt-4o-mini",
               "legacy_metadata" => %{"source" => "legacy"}
             } = evidence["models"]["openai:gpt-4o-mini"]

      scenario =
        get_in(evidence, [
          "models",
          "openai:gpt-4o-mini",
          "surfaces",
          "openai.responses",
          "scenarios",
          "basic"
        ])

      assert scenario["proof"] == "fixture_replay"

      assert [
               %{
                 "status" => "pass",
                 "checked_at" => @checked_at,
                 "mode" => "record",
                 "fixtures" => ["basic"],
                 "failure_layer" => nil,
                 "legacy_metadata" => %{"attempt" => 3}
               }
             ] = scenario["observations"]
    end

    test "keeps the current schema unchanged" do
      evidence = %{"schema_version" => 1, "generated_at" => @checked_at, "models" => %{}}
      assert Evidence.migrate(evidence) === evidence
    end

    test "rejects unknown schema versions instead of treating them as legacy state" do
      assert_raise ArgumentError, ~r/unsupported compatibility evidence schema version: 2/, fn ->
        Evidence.migrate(%{"schema_version" => 2, "models" => %{}})
      end
    end

    test "checked-in migration preserves legacy observations as new evidence is added" do
      path = Path.expand("../../../priv/model_compat_scenarios.json", __DIR__)
      content = File.read!(path)
      evidence = Jason.decode!(content)

      legacy_entries =
        for {model_spec, model} <- evidence["models"],
            {_surface_id, surface} <- model["surfaces"],
            {_scenario_id, scenario} <- surface["scenarios"],
            observation <- scenario["observations"],
            observation["checked_at"] <= "2026-07-17T14:17:49Z" do
          {model_spec, observation}
        end

      observations = Enum.map(legacy_entries, &elem(&1, 1))

      assert evidence["schema_version"] == 1
      assert legacy_entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length() == 689
      assert length(observations) == 780
      assert Enum.frequencies_by(observations, & &1["status"]) == %{"fail" => 132, "pass" => 648}
      assert Enum.frequencies_by(observations, & &1["mode"]) == %{"record" => 766, "replay" => 14}
      assert Enum.sum(Enum.map(observations, &length(&1["fixtures"]))) == 787
      assert Enum.count(observations, & &1["error"]) == 132
      assert observations |> Enum.map(& &1["checked_at"]) |> Enum.uniq() |> length() == 174
      assert Evidence.canonical_json(evidence) == content
    end
  end

  describe "record/5" do
    test "appends observations for the recorded execution surface" do
      evidence = evidence_with_surface(%{"basic" => observation("pass")})
      checked_at = ~U[2026-07-16 12:00:00Z]

      result = %{
        model_spec: "openai:gpt-4o-mini",
        scenarios: [
          %{
            "scenario" => "basic",
            "status" => "fail",
            "fixtures" => ["basic"],
            "failure_layer" => "assertion",
            "error" => "expected response"
          }
        ]
      }

      updated =
        Evidence.record(evidence, [result], checked_at, "replay",
          surface_resolver: fn _model_spec, _operation, _fixtures -> "openai.responses" end
        )

      observations =
        get_in(updated, [
          "models",
          "openai:gpt-4o-mini",
          "surfaces",
          "openai.responses",
          "scenarios",
          "basic",
          "observations"
        ])

      assert Enum.map(observations, & &1["status"]) == ["pass", "fail"]
      assert updated["generated_at"] == "2026-07-16T12:00:00Z"
    end

    test "rejects replay that follows a different execution surface" do
      evidence = evidence_with_surface(%{"basic" => observation("pass")})

      result = %{
        model_spec: "openai:gpt-4o-mini",
        scenarios: [
          %{
            "scenario" => "basic",
            "status" => "pass",
            "fixtures" => ["basic"],
            "failure_layer" => nil,
            "error" => nil
          }
        ]
      }

      assert_raise ArgumentError, ~r/replay surface changed/, fn ->
        Evidence.record(evidence, [result], @as_of, "replay",
          surface_resolver: fn _model_spec, _operation, _fixtures ->
            "openai.chat_completions"
          end
        )
      end
    end
  end

  describe "support tiers" do
    test "derives first-class only from a complete current baseline" do
      scenarios =
        :text
        |> ScenarioCatalog.baseline_scenarios()
        |> Map.new(&{&1, observation("pass")})

      status =
        scenarios
        |> evidence_with_surface()
        |> Evidence.support_status("openai:gpt-4o-mini", :text, as_of: @as_of)

      assert status.tier == :first_class
      assert status.reason == :complete_current_baseline
      assert status.missing_scenarios == []
    end

    test "derives best-effort from partial current baseline evidence" do
      status =
        %{"basic" => observation("pass")}
        |> evidence_with_surface()
        |> Evidence.support_status("openai:gpt-4o-mini", :text, as_of: @as_of)

      assert status.tier == :best_effort
      assert status.reason == :partial_current_baseline
      assert "streaming" in status.missing_scenarios
    end

    test "keeps missing and stale evidence experimental" do
      empty_status =
        Evidence.support_status(
          %{"schema_version" => 1, "models" => %{}},
          "openai:gpt-4o-mini",
          :text,
          as_of: @as_of
        )

      stale_status =
        %{"basic" => observation("pass", "2025-01-01T00:00:00Z")}
        |> evidence_with_surface()
        |> Evidence.support_status("openai:gpt-4o-mini", :text, as_of: @as_of)

      assert empty_status.tier == :experimental
      assert empty_status.reason == :missing_evidence
      assert stale_status.tier == :experimental
      assert stale_status.reason == :missing_or_stale_evidence
    end

    test "derives unsupported with a classified baseline failure reason" do
      status =
        %{"basic" => observation("fail", @checked_at, "provider_drift")}
        |> evidence_with_surface()
        |> Evidence.support_status("openai:gpt-4o-mini", :text, as_of: @as_of)

      assert status.tier == :unsupported
      assert status.reason == :baseline_failure
      assert status.scenario == "basic"
      assert status.failure_layer == "provider_drift"
    end

    test "reports undeclared operations as unsupported without consulting evidence" do
      status =
        Evidence.support_status(
          evidence_with_surface(%{"basic" => observation("pass")}),
          "openai:gpt-4o-mini",
          :image,
          declared?: false,
          as_of: @as_of
        )

      assert status.tier == :unsupported
      assert status.reason == :operation_not_declared
    end

    test "keeps evidence for models missing from the current catalog experimental" do
      evidence =
        %{"basic" => observation("pass")}
        |> evidence_with_surface()
        |> Evidence.annotate_declarations(fn _model_spec -> {:error, :unknown_model} end)

      status =
        Evidence.support_status(evidence, "openai:gpt-4o-mini", :text, as_of: @as_of)

      assert status.tier == :experimental
      assert status.reason == :surface_declaration_unknown
      assert status.checked_at == @checked_at
    end
  end

  describe "failure classification and execution surfaces" do
    test "classifies every stable failure layer" do
      assert Evidence.classify_failure("unknown model") == "resolution"
      assert Evidence.classify_failure("execution plan unavailable") == "planning"
      assert Evidence.classify_failure("failed to encode request body") == "encoding"
      assert Evidence.classify_failure("connection timed out") == "transport"
      assert Evidence.classify_failure("failed to decode response") == "decoding"

      assert Evidence.classify_failure("response builder materialization failed") ==
               "materialization"

      assert Evidence.classify_failure("expected true") == "assertion"
      assert Evidence.classify_failure("Provider response error (404)") == "provider_drift"

      assert Evidence.failure_layers() ==
               ~w(resolution planning encoding transport decoding materialization assertion provider_drift)
    end

    test "derives the exact wire surface from recorded fixture URLs" do
      root = Path.expand("../../support/fixtures", __DIR__)

      assert Evidence.fixture_surface(root, "openai:gpt-4o-mini", :text, ["basic"]) ==
               "openai.responses"

      assert Evidence.fixture_surface(
               root,
               "anthropic:claude-sonnet-4-5-20250929",
               :text,
               ["web_fetch_basic"]
             ) == "anthropic.messages"
    end
  end

  describe "deterministic output" do
    test "canonical JSON recursively sorts keys" do
      first = %{"models" => %{"b" => %{}, "a" => %{}}, "schema_version" => 1}
      second = %{"schema_version" => 1, "models" => %{"a" => %{}, "b" => %{}}}

      assert Evidence.canonical_json(first) == Evidence.canonical_json(second)
      assert Evidence.canonical_json(first) =~ ~s("a": {})
    end

    test "support reference is deterministic and catalog-derived" do
      evidence = evidence_with_surface(%{"basic" => observation("pass")})

      first = SupportReference.render(evidence, as_of: @as_of)
      second = SupportReference.render(evidence, as_of: @as_of)

      assert first == second
      assert first =~ "openai.responses"
      assert first =~ "text → text"
      assert first =~ "Best-effort"
    end
  end

  describe "loading and writing" do
    setup do
      %{directory: tmp_dir!()}
    end

    test "load/2 migrates legacy files and returns read and decode errors", %{
      directory: directory
    } do
      legacy_path = Path.join(directory, "legacy.json")
      invalid_path = Path.join(directory, "invalid.json")
      File.write!(legacy_path, Jason.encode!(%{"openai:gpt-4o-mini" => %{"scenarios" => %{}}}))
      File.write!(invalid_path, "{")

      assert {:ok, %{"schema_version" => 1, "models" => %{"openai:gpt-4o-mini" => model}}} =
               Evidence.load(legacy_path)

      assert model == %{"provider" => "openai", "model" => "gpt-4o-mini", "surfaces" => %{}}
      assert {:error, :enoent} = Evidence.load(Path.join(directory, "missing.json"))
      assert {:error, %Jason.DecodeError{}} = Evidence.load(invalid_path)
    end

    test "load!/2 raises with the underlying reason", %{directory: directory} do
      assert_raise ArgumentError, "cannot load compatibility evidence: :enoent", fn ->
        Evidence.load!(Path.join(directory, "missing.json"))
      end
    end

    test "write!/2 writes canonical JSON that loads back unchanged", %{directory: directory} do
      path = Path.join(directory, "evidence.json")
      evidence = evidence_with_surface(%{"basic" => observation("pass")})

      assert :ok = Evidence.write!(path, evidence)
      assert File.read!(path) == Evidence.canonical_json(evidence)
      assert Evidence.load!(path) == evidence
    end
  end

  describe "legacy migration defaults" do
    test "uses unrecorded fallback surfaces and tolerates unknown scenarios and model specs" do
      legacy = %{
        "openai:gpt-4o-mini" => %{
          "scenarios" => %{
            "basic" => %{"last_checked" => @checked_at, "error" => "connection timed out"},
            "retired_scenario" => %{"status" => "pass", "last_checked" => @checked_at}
          }
        },
        "bare-model" => "not a model state"
      }

      evidence = Evidence.migrate(legacy)
      surface = evidence["models"]["openai:gpt-4o-mini"]["surfaces"]["openai.unrecorded_text"]

      assert Map.keys(evidence["models"]["openai:gpt-4o-mini"]["surfaces"]) == [
               "openai.unrecorded_text"
             ]

      assert [observation] = surface["scenarios"]["basic"]["observations"]
      assert observation["status"] == "fail"
      assert observation["mode"] == "unknown"
      assert observation["failure_layer"] == "transport"
      assert surface["scenarios"]["retired_scenario"]["proof"] == "unknown"

      assert evidence["models"]["bare-model"] == %{
               "provider" => "unknown",
               "model" => "bare-model",
               "surfaces" => %{}
             }
    end
  end

  describe "record/5 result shapes" do
    test "records a single-scenario result and classifies its error" do
      result = %{
        model_spec: "openai:gpt-4o-mini",
        scenario: "basic",
        status: :fail,
        fixtures: ["basic"],
        failure_layer: nil,
        error: "failed to decode response"
      }

      updated = Evidence.record(%{}, [result], ~U[2026-07-16 12:00:00.123Z], "record")

      assert [observation] =
               get_in(updated, [
                 "models",
                 "openai:gpt-4o-mini",
                 "surfaces",
                 "openai.unrecorded_text",
                 "scenarios",
                 "basic",
                 "observations"
               ])

      assert observation == %{
               "status" => "fail",
               "checked_at" => "2026-07-16T12:00:00Z",
               "mode" => "record",
               "fixtures" => ["basic"],
               "failure_layer" => "decoding",
               "error" => "failed to decode response"
             }
    end

    test "ignores a result without a scenario" do
      result = %{model_spec: "openai:gpt-4o-mini", scenario: nil}

      updated = Evidence.record(%{}, [result], @as_of, "record")

      assert updated["models"]["openai:gpt-4o-mini"]["surfaces"] == %{}
    end

    test "keeps the recorded surface when the resolver finds none" do
      evidence = evidence_with_surface(%{"basic" => observation("pass")})
      result = %{model_spec: "openai:gpt-4o-mini", scenarios: [scenario_result("pass")]}

      updated = Evidence.record(evidence, [result], @as_of, "replay")
      surfaces = updated["models"]["openai:gpt-4o-mini"]["surfaces"]

      assert Map.keys(surfaces) == ["openai.responses"]
      assert length(surfaces["openai.responses"]["scenarios"]["basic"]["observations"]) == 2
    end

    test "allows a recorded run to move a scenario to a new surface" do
      evidence = evidence_with_surface(%{"basic" => observation("pass")})
      result = %{model_spec: "openai:gpt-4o-mini", scenarios: [scenario_result("pass")]}

      updated =
        Evidence.record(evidence, [result], @as_of, "record",
          surface_resolver: fn _model_spec, _operation, _fixtures -> "openai.chat_completions" end
        )

      surfaces = updated["models"]["openai:gpt-4o-mini"]["surfaces"]

      assert [%{"mode" => "record"}] =
               surfaces["openai.chat_completions"]["scenarios"]["basic"]["observations"]

      assert [%{"mode" => "replay"}] =
               surfaces["openai.responses"]["scenarios"]["basic"]["observations"]
    end
  end

  describe "resolve_surfaces/2" do
    test "renames provider.operation placeholders and keeps other unresolved surfaces" do
      evidence =
        evidence_with_surfaces(%{
          "openai.text" => %{"basic" => observation("pass")},
          "openai.legacy" => %{"usage" => observation("pass")}
        })

      resolved = Evidence.resolve_surfaces(evidence, fn _spec, _operation, _fixtures -> nil end)

      assert resolved["models"]["openai:gpt-4o-mini"]["surfaces"] |> Map.keys() |> Enum.sort() ==
               ["openai.legacy", "openai.unrecorded_text"]
    end

    test "merges observations when two surfaces resolve to the same surface" do
      earlier = observation("pass", "2026-06-01T00:00:00Z")
      later = observation("fail", @checked_at, "decoding")

      evidence =
        evidence_with_surfaces(%{
          "openai.a" => %{"basic" => earlier},
          "openai.b" => %{"basic" => later}
        })

      evidence =
        update_in(
          evidence,
          ["models", "openai:gpt-4o-mini", "surfaces", "openai.b", "scenarios", "basic"],
          &Map.update!(&1, "observations", fn observations -> observations ++ [earlier] end)
        )

      resolved =
        Evidence.resolve_surfaces(evidence, fn _spec, :text, _fixtures -> "openai.responses" end)

      assert %{"openai.responses" => surface} =
               resolved["models"]["openai:gpt-4o-mini"]["surfaces"]

      assert Enum.map(surface["scenarios"]["basic"]["observations"], & &1["checked_at"]) == [
               "2026-06-01T00:00:00Z",
               @checked_at
             ]
    end

    test "rejects surfaces with an unknown operation" do
      evidence =
        put_in(
          evidence_with_surface(%{}),
          ["models", "openai:gpt-4o-mini", "surfaces", "openai.responses", "operation"],
          "teleport"
        )

      assert_raise ArgumentError, ~s(unknown evidence operation: "teleport"), fn ->
        Evidence.resolve_surfaces(evidence, fn _spec, _operation, _fixtures -> nil end)
      end
    end
  end

  describe "support status edge cases" do
    test "treats operations without a fixture-backed baseline as experimental" do
      evidence =
        put_in(
          evidence_with_surface(%{"ocr_basic" => observation("pass")}),
          ["models", "openai:gpt-4o-mini", "surfaces", "openai.responses", "operation"],
          "ocr"
        )

      status = Evidence.support_status(evidence, "openai:gpt-4o-mini", :ocr, as_of: @as_of)

      assert status.tier == :experimental
      assert status.reason == :no_fixture_backed_baseline
      assert status.required_scenarios == []
      assert status.checked_at == @checked_at
    end

    test "treats a surface without observations as missing evidence" do
      evidence =
        evidence_with_surface(%{"basic" => observation("pass")})
        |> put_in(
          ["models", "openai:gpt-4o-mini", "surfaces", "openai.responses", "scenarios"],
          %{"basic" => %{"proof" => "fixture_replay"}, "usage" => %{"observations" => []}}
        )

      status = Evidence.support_status(evidence, "openai:gpt-4o-mini", :text, as_of: @as_of)

      assert status.tier == :experimental
      assert status.reason == :missing_evidence
      assert status.surface == "openai.responses"
      assert status.missing_scenarios == ScenarioCatalog.baseline_scenarios(:text)
    end

    test "does not count passes with missing or unparseable timestamps as fresh" do
      status =
        %{"basic" => observation("pass", nil), "usage" => observation("pass", "last week")}
        |> evidence_with_surface()
        |> Evidence.support_status("openai:gpt-4o-mini", :text, as_of: "2026-07-16T00:00:00Z")

      assert status.tier == :experimental
      assert status.reason == :missing_or_stale_evidence
    end

    test "rejects an unparseable as_of timestamp" do
      evidence = evidence_with_surface(%{"basic" => observation("pass")})

      assert_raise ArgumentError, ~r/invalid evidence timestamp "yesterday"/, fn ->
        Evidence.support_status(evidence, "openai:gpt-4o-mini", :text, as_of: "yesterday")
      end
    end

    test "reports surfaces whose operation is not declared by the catalog as unsupported" do
      status =
        %{"basic" => observation("pass")}
        |> evidence_with_surface()
        |> Evidence.support_status("openai:gpt-4o-mini", :text,
          declaration: "not_declared",
          as_of: @as_of
        )

      assert status.tier == :unsupported
      assert status.reason == :operation_not_declared
      assert status.surface == "openai.responses"
      assert status.checked_at == @checked_at
    end

    test "model_surface_statuses/3 returns one status per surface sorted by surface" do
      evidence =
        evidence_with_surfaces(%{
          "openai.responses" => %{"basic" => observation("pass")},
          "openai.chat_completions" => %{"basic" => observation("fail", @checked_at, "decoding")}
        })

      statuses = Evidence.model_surface_statuses(evidence, "openai:gpt-4o-mini", as_of: @as_of)

      assert Enum.map(statuses, &{&1.surface, &1.tier}) == [
               {"openai.chat_completions", :unsupported},
               {"openai.responses", :best_effort}
             ]

      assert Evidence.model_surface_statuses(evidence, "openai:unknown") == []
    end

    test "annotate_declarations/1 reads operation declarations from the catalog" do
      evidence =
        %{
          "openai.responses" => %{"basic" => observation("pass")},
          "openai.images" => %{"image_basic" => observation("pass")}
        }
        |> evidence_with_surfaces()
        |> put_in(
          ["models", "openai:gpt-4o-mini", "surfaces", "openai.images", "operation"],
          "image"
        )
        |> Evidence.annotate_declarations()

      model = evidence["models"]["openai:gpt-4o-mini"]

      assert model["catalog_status"] == "present"
      assert "text" in model["declared_operations"]
      refute "image" in model["declared_operations"]
      assert model["surfaces"]["openai.responses"]["declaration"] == "declared"
      assert model["surfaces"]["openai.images"]["declaration"] == "not_declared"
    end

    test "classify_failure/1 passes nil through" do
      assert Evidence.classify_failure(nil) == nil
    end
  end

  describe "fixture_surface/4" do
    setup do
      %{root: tmp_dir!()}
    end

    test "classifies Bedrock and unknown text paths from multi-step fixtures", %{root: root} do
      write_fixture(root, "amazon_bedrock", "model.v1:0", "converse", [
        %{"request" => %{"url" => "https://bedrock.example/model/x/converse"}},
        %{"request" => %{"url" => "https://bedrock.example/model/x/invoke"}}
      ])

      write_fixture(root, "amazon_bedrock", "model.v1:0", "other", %{
        "request" => %{"url" => "https://bedrock.example/v1/other"}
      })

      assert Evidence.fixture_surface(root, "amazon_bedrock:model.v1:0", :text, [
               "converse",
               "other"
             ]) == "amazon_bedrock.bedrock_converse+bedrock_invoke+text"
    end

    test "uses the operation name for non-text surfaces and nil without fixtures", %{root: root} do
      write_fixture(root, "openai", "text-embedding-3-small", "embed_basic", %{
        "request" => %{"url" => "https://api.example/v1/embeddings"}
      })

      assert Evidence.fixture_surface(root, "openai:text-embedding-3-small", :embedding, [
               "embed_basic"
             ]) == "openai.embedding"

      assert Evidence.fixture_surface(root, "openai:text-embedding-3-small", :embedding, [
               "missing"
             ]) == nil
    end
  end

  defp write_fixture(root, provider, model_id, fixture, data) do
    directory = Path.join([root, provider, String.replace(model_id, ~r/[-.:\/]/, "_")])
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "#{fixture}.json"), Jason.encode!(data))
  end

  defp scenario_result(status) do
    %{
      "scenario" => "basic",
      "status" => status,
      "fixtures" => ["basic"],
      "failure_layer" => nil,
      "error" => nil
    }
  end

  defp tmp_dir! do
    directory =
      Path.join(System.tmp_dir!(), "req-llm-evidence-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    directory
  end

  defp evidence_with_surfaces(surfaces) do
    path = ["models", "openai:gpt-4o-mini", "surfaces"]

    surfaces =
      Map.new(surfaces, fn {surface_id, scenarios} ->
        {surface_id, get_in(evidence_with_surface(scenarios), path ++ ["openai.responses"])}
      end)

    put_in(evidence_with_surface(%{}), path, surfaces)
  end

  defp evidence_with_surface(scenarios) do
    scenario_entries =
      Map.new(scenarios, fn {scenario_id, observation} ->
        {scenario_id,
         %{
           "proof" => "fixture_replay",
           "observations" => [observation]
         }}
      end)

    %{
      "schema_version" => 1,
      "generated_at" => @checked_at,
      "models" => %{
        "openai:gpt-4o-mini" => %{
          "provider" => "openai",
          "model" => "gpt-4o-mini",
          "surfaces" => %{
            "openai.responses" => %{
              "provider" => "openai",
              "operation" => "text",
              "scenarios" => scenario_entries
            }
          }
        }
      }
    }
  end

  defp observation(status, checked_at \\ @checked_at, failure_layer \\ nil) do
    %{
      "status" => status,
      "checked_at" => checked_at,
      "mode" => "replay",
      "fixtures" => ["basic"],
      "failure_layer" => failure_layer,
      "error" => if(status == "pass", do: nil, else: "failure")
    }
  end
end

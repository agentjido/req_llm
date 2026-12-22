defmodule ReqLLM.MigrationAuditTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Migration

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "req-llm-migration-audit-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    %{directory: directory}
  end

  describe "input validation" do
    test "rejects options that are not a list" do
      assert error_messages(Migration.audit(".", %{exclude: "deps"})) == [
               "Audit options must be a keyword list."
             ]
    end

    test "rejects a path argument that is neither a string nor a list" do
      assert error_messages(Migration.audit(:lib)) == [
               "Audit paths must be a string or list of strings."
             ]
    end

    test "rejects an exclude value that is neither a string nor a list", %{directory: directory} do
      report = Migration.audit(directory, exclude: :deps)

      assert report["status"] == "error"
      assert report["summary"]["files_scanned"] == 0

      assert report["errors"] == [
               %{
                 "file" => nil,
                 "message" => "Excluded paths must be a string or list of strings."
               }
             ]
    end

    test "scans the current directory when the path list is empty", %{directory: directory} do
      File.write!(Path.join(directory, "sample.ex"), stream_text_bang_source())

      report = File.cd!(directory, fn -> Migration.audit([]) end)

      assert report["summary"]["files_scanned"] == 1
      assert [%{"file" => "sample.ex", "id" => "req_llm.stream_text_bang"}] = report["findings"]
    end

    test "skips symbolic links instead of following them", %{directory: directory} do
      target = Path.join(directory, "target.ex")
      File.write!(target, stream_text_bang_source())
      :ok = File.ln_s(target, Path.join(directory, "link.ex"))

      report = Migration.audit(directory)

      assert report["summary"]["files_scanned"] == 1
      assert [%{"file" => file}] = report["findings"]
      assert Path.basename(file) == "target.ex"
    end
  end

  describe "remote call detection" do
    test "detects deprecated calls written with an Elixir module atom", %{directory: directory} do
      findings =
        audit_findings(directory, """
        defmodule AtomReceiver do
          def run(client) do
            :"Elixir.ReqLLM".stream_text!("openai:gpt-4o", "hi")
            :req_llm.stream_text!("openai:gpt-4o", "hi")
            client.stream_text!("openai:gpt-4o", "hi")
          end
        end
        """)

      assert [finding] = findings
      assert finding["line"] == 3
      assert finding["contract"] == "ReqLLM.stream_text!/2"
      assert finding["category"] == "deprecated_api"
    end
  end

  describe "legacy provider options" do
    test "reports the source line and syntax error for an invalid file", %{directory: directory} do
      path = Path.join(directory, "invalid.ex")
      File.write!(path, "defmodule Invalid do\n  bad = )\nend\n")
      assert [message] = error_messages(Migration.audit(path))
      assert message =~ "Source could not be parsed at line 2"
      assert message =~ ")"
      refute message =~ "cannot convert"

      File.write!(path, "defmodule Unclosed do\n  :ok\n")
      assert [message] = error_messages(Migration.audit(path))
      assert message =~ "Source could not be parsed at line 1"
      assert message =~ "end"
    end

    test "checks explicit providers in updates and continues past an unknown base", %{
      directory: directory
    } do
      findings =
        audit_findings(directory, """
        defmodule Example do
          def run(model) do
            ReqLLM.generate_text(%LLMDB.Model{model | id: "other"}, "hi", provider_options: [store: false])
            ReqLLM.generate_text(%LLMDB.Model{model | provider: :openai}, "hi", provider_options: [store: false])
            ReqLLM.generate_text(%{model | provider: "openai"}, "hi", provider_options: [store: false])
            ReqLLM.generate_text("openai:gpt-4o", "hi", provider_options: [store: false])
          end
        end
        """)

      assert finding_lines(findings, "v2.legacy_provider_options") == [4, 5, 6]
    end

    test "recognizes literal model specs in tuple, map and struct form", %{directory: directory} do
      findings =
        audit_findings(directory, """
        defmodule ModelForms do
          def run do
            ReqLLM.generate_text({:openai, "gpt-4o"}, "hi", provider_options: [store: false])
            ReqLLM.generate_text(%{provider: :openai, id: "gpt-4o"}, "hi", provider_options: [store: false])
            ReqLLM.generate_text(%LLMDB.Model{provider: "openai", id: "gpt-4o"}, "hi", provider_options: [store: false])
            ReqLLM.generate_text({"openai:gpt-4o", provider_options: [store: false]}, "hi")
          end
        end
        """)

      assert finding_lines(findings, "v2.legacy_provider_options") == [3, 4, 5, 6]
    end

    test "ignores models whose provider cannot be determined", %{directory: directory} do
      findings =
        audit_findings(directory, """
        defmodule UnknownProvider do
          def run(provider) do
            ReqLLM.generate_text("gpt-4o", "hi", provider_options: [store: false])
            ReqLLM.generate_text(%{id: "gpt-4o"}, "hi", provider_options: [store: false])
            ReqLLM.generate_text(%{provider: provider, id: "gpt-4o"}, "hi", provider_options: [store: false])
          end
        end
        """)

      assert findings == []
    end

    test "flags anything other than a single matching provider namespace", %{directory: directory} do
      findings =
        audit_findings(directory, """
        defmodule Namespaces do
          def run do
            ReqLLM.generate_text("openai:gpt-4o", "hi", provider_options: [])
            ReqLLM.generate_text("openai:gpt-4o", "hi", provider_options: %{"openai" => %{store: false}})
            ReqLLM.generate_text("openai:gpt-4o", "hi", provider_options: [openai: [store: false], user: "u"])
            ReqLLM.generate_text("openai:gpt-4o", "hi", provider_options: [anthropic: [top_k: 1]])
          end
        end
        """)

      assert finding_lines(findings, "v2.legacy_provider_options") == [5, 6]
    end
  end

  describe "raw stream field matching" do
    test "detects the stream field inside a struct update", %{directory: directory} do
      findings =
        audit_findings(directory, """
        defmodule StreamUpdate do
          def run(response, stream, usage) do
            %ReqLLM.StreamResponse{response | stream: stream}
            %ReqLLM.StreamResponse{response | usage: usage}
          end
        end
        """)

      assert finding_lines(findings, "v2.raw_stream_field") == [3]
    end
  end

  describe "implicit output validation" do
    test "flags object calls unless options are dynamic or set a policy", %{directory: directory} do
      findings =
        audit_findings(directory, """
        defmodule ObjectCalls do
          def run(schema, opts) do
            ReqLLM.generate_object("openai:gpt-4o", "hi", schema)
            ReqLLM.Generation.stream_object("openai:gpt-4o", "hi", schema, temperature: 0)
            ReqLLM.generate_object("openai:gpt-4o", "hi", schema, output_validation: :strict)
            ReqLLM.generate_object("openai:gpt-4o", "hi", schema, opts)
            ReqLLM.generate_object("openai:gpt-4o", "hi")
            ReqLLM.generate_object(opts, "hi", schema)
          end
        end
        """)

      assert finding_lines(findings, "v2.implicit_output_validation") == [3, 4]
    end
  end

  describe "format_human/1" do
    test "lists findings with markers, guidance and errors before the summary" do
      report = %{
        "status" => "error",
        "summary" => %{"files_scanned" => 2, "actionable" => 1, "advisory" => 1, "errors" => 2},
        "findings" => [
          %{
            "actionable" => true,
            "file" => "lib/a.ex",
            "line" => 3,
            "column" => 5,
            "id" => "req_llm.stream_text_bang",
            "message" => "ReqLLM.stream_text!/3 is deprecated.",
            "replacement" => "ReqLLM.stream_text/3",
            "guide" => "https://example.test/bang"
          },
          %{
            "actionable" => false,
            "file" => "lib/b.ex",
            "line" => 1,
            "column" => 1,
            "id" => "v2.provider_behaviour",
            "message" => "Provider.",
            "replacement" => "Provider v2",
            "guide" => "https://example.test/provider"
          }
        ],
        "errors" => [
          %{"file" => "lib/missing", "message" => "Path could not be read: no such file"},
          %{"file" => nil, "message" => "Audit paths must be strings."}
        ]
      }

      assert Migration.format_human(report) ==
               Enum.join(
                 [
                   "ReqLLM V2 migration audit: ERROR",
                   "! lib/a.ex:3:5 req_llm.stream_text_bang",
                   "  ReqLLM.stream_text!/3 is deprecated.",
                   "  Replace: ReqLLM.stream_text/3",
                   "  Guide: https://example.test/bang",
                   "i lib/b.ex:1:1 v2.provider_behaviour",
                   "  Provider.",
                   "  Replace: Provider v2",
                   "  Guide: https://example.test/provider",
                   "x lib/missing: Path could not be read: no such file",
                   "x Audit paths must be strings.",
                   "2 files, 1 actionable, 1 advisory, 2 errors"
                 ],
                 "\n"
               )
    end
  end

  defp audit_findings(directory, source) do
    path = Path.join(directory, "sample.ex")
    File.write!(path, source)
    report = Migration.audit(path)
    assert report["errors"] == []
    report["findings"]
  end

  defp finding_lines(findings, id) do
    findings
    |> Enum.filter(&(&1["id"] == id))
    |> Enum.map(& &1["line"])
  end

  defp error_messages(report) do
    assert report["status"] == "error"
    Enum.map(report["errors"], & &1["message"])
  end

  defp stream_text_bang_source do
    "defmodule Sample do\n  def run, do: ReqLLM.stream_text!(\"openai:gpt-4o\", \"hi\")\nend\n"
  end
end

defmodule Mix.Tasks.ReqLlm.ModelSupportTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ModelSupport

  test "targets the checked-in evidence and reference artifacts" do
    assert ModelSupport.evidence_path() == Path.expand("priv/model_compat_scenarios.json")
    assert ModelSupport.reference_path() == Path.expand("guides/model-support.md")
    assert File.exists?(ReqLLM.Compatibility.Evidence.default_path())
  end

  test "the checked-in evidence and reference use the canonical format" do
    evidence = ReqLLM.Compatibility.Evidence.load!(ModelSupport.evidence_path())

    assert File.read!(ModelSupport.evidence_path()) ==
             ReqLLM.Compatibility.Evidence.canonical_json(evidence)

    assert File.read!(ModelSupport.reference_path()) ==
             ReqLLM.Compatibility.SupportReference.render(evidence)
  end

  @tag :tmp_dir
  test "checks generated artifacts against a fixed catalog fixture", %{tmp_dir: tmp_dir} do
    evidence = File.read!(ModelSupport.evidence_path())

    resolver = fn
      "openai:gpt-4o-mini" -> {:ok, ReqLLM.Test.ModelFixtures.openai_4o("gpt-4o-mini")}
      _ -> {:error, :unknown_model}
    end

    File.cd!(tmp_dir, fn ->
      for directory <- ["priv", "guides"], do: File.mkdir_p!(directory)
      File.write!(ModelSupport.evidence_path(), evidence)
      capture_io(fn -> ModelSupport.run(["--generate"], catalog_resolver: resolver) end)

      output = capture_io(fn -> ModelSupport.run(["--check"], catalog_resolver: resolver) end)
      assert output =~ "Compatibility evidence and support reference are current"

      File.write!(ModelSupport.reference_path(), "out of date")

      assert_raise Mix.Error,
                   ~r/Compatibility evidence or support reference is not generated/,
                   fn ->
                     ModelSupport.run(["--check"], catalog_resolver: resolver)
                   end
    end)
  end

  test "refreshes catalog declarations and fixture-backed surfaces before checking" do
    evidence = ReqLLM.Compatibility.Evidence.load!(ModelSupport.evidence_path())

    stale =
      evidence
      |> put_in(
        ["models", "openai:gpt-4o-mini", "catalog_status"],
        "missing"
      )
      |> put_in(
        ["models", "openai:gpt-4o-mini", "surfaces", "openai.responses", "declaration"],
        "unknown"
      )

    catalog_resolver = fn
      "openai:gpt-4o-mini" ->
        ReqLLM.model("openai:gpt-4o-mini")

      _model_spec ->
        {:error, :unknown_model}
    end

    refreshed = ModelSupport.refresh_evidence(stale, catalog_resolver)

    assert get_in(refreshed, ["models", "openai:gpt-4o-mini", "catalog_status"]) == "present"

    assert get_in(refreshed, [
             "models",
             "openai:gpt-4o-mini",
             "surfaces",
             "openai.responses",
             "declaration"
           ]) == "declared"
  end

  test "prints evidence-backed model surface status without changing resolution" do
    Mix.Task.reenable("req_llm.model_support")
    before_resolution = ReqLLM.model("openai:gpt-4o-mini")

    output =
      capture_io(fn ->
        ModelSupport.run(["--model", "openai:gpt-4o-mini"])
      end)

    assert output =~ "openai:gpt-4o-mini"
    assert output =~ "openai.responses"
    assert ReqLLM.model("openai:gpt-4o-mini") == before_resolution
  end

  test "rejects invalid options" do
    Mix.Task.reenable("req_llm.model_support")

    assert_raise Mix.Error, ~r/Invalid options/, fn ->
      ModelSupport.run(["--unknown"])
    end
  end
end

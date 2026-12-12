defmodule Mix.Tasks.ReqLlm.ModelSupportTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ModelSupport
  alias ReqLLM.Compatibility.{Evidence, SupportReference}

  @model "openai:gpt-4o-mini"

  test "targets the checked-in evidence and reference artifacts" do
    assert ModelSupport.evidence_path() == Path.expand("priv/model_compat_scenarios.json")
    assert ModelSupport.reference_path() == Path.expand("guides/model-support.md")
    assert File.exists?(Evidence.default_path())
  end

  test "the checked-in evidence and reference use the canonical format" do
    evidence = Evidence.load!(ModelSupport.evidence_path())

    assert File.read!(ModelSupport.evidence_path()) ==
             Evidence.canonical_json(evidence)

    assert File.read!(ModelSupport.reference_path()) ==
             SupportReference.render(evidence)
  end

  @tag :tmp_dir
  test "checks generated artifacts against a fixed catalog fixture", %{tmp_dir: tmp_dir} do
    evidence = File.read!(ModelSupport.evidence_path())

    resolver = fn
      @model -> {:ok, ReqLLM.Test.ModelFixtures.openai_4o("gpt-4o-mini")}
      _ -> {:error, :unknown_model}
    end

    File.cd!(tmp_dir, fn ->
      for directory <- ["priv", "guides"], do: File.mkdir_p!(directory)
      File.write!(ModelSupport.evidence_path(), evidence)
      assert support(["--generate"], catalog_resolver: resolver) =~ "Generated"

      assert support(["--check"], catalog_resolver: resolver) =~
               "Compatibility evidence and support reference are current"

      File.write!(ModelSupport.reference_path(), "out of date")

      assert_raise Mix.Error,
                   ~r/Compatibility evidence or support reference is not generated/,
                   fn ->
                     ModelSupport.run(["--check"], catalog_resolver: resolver)
                   end
    end)
  end

  test "refreshes catalog declarations and fixture-backed surfaces before checking" do
    evidence = Evidence.load!(ModelSupport.evidence_path())

    stale =
      evidence
      |> put_in(
        ["models", @model, "catalog_status"],
        "missing"
      )
      |> put_in(
        ["models", @model, "surfaces", "openai.responses", "declaration"],
        "unknown"
      )

    catalog_resolver = fn
      @model ->
        ReqLLM.model(@model)

      _model_spec ->
        {:error, :unknown_model}
    end

    refreshed = ModelSupport.refresh_evidence(stale, catalog_resolver)

    assert get_in(refreshed, ["models", @model, "catalog_status"]) == "present"

    assert get_in(refreshed, [
             "models",
             @model,
             "surfaces",
             "openai.responses",
             "declaration"
           ]) == "declared"
  end

  test "prints evidence-backed model surface status without changing resolution" do
    before_resolution = ReqLLM.model(@model)
    output = support(["--model", @model])
    assert output =~ @model
    assert output =~ "openai.responses"
    assert ReqLLM.model(@model) == before_resolution
  end

  test "marks a model without evidence as experimental" do
    spec = "openai:missing-evidence-for-test"
    assert String.trim(support(["--model", spec])) == "#{spec}: experimental (missing evidence)"
  end

  test "rejects invalid options" do
    assert_raise Mix.Error, ~r/Invalid options/, fn ->
      ModelSupport.run(["--unknown"])
    end
  end

  defp support(args, opts \\ []) do
    capture_io(fn -> ModelSupport.run(args, opts) end)
  end
end

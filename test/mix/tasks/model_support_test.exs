defmodule Mix.Tasks.ReqLlm.ModelSupportTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ModelSupport

  # These text offers were present when the checked-in evidence was generated.
  # Keep them local to this test. The CLI must still detect real catalog changes.
  @historical_text_offers [
    openrouter: ~w(
      amazon/nova-premier-v1
      google/gemini-2.5-pro
      google/gemini-2.5-pro-preview
      google/gemini-3.1-flash-lite-preview
      mancer/weaver
      mistralai/devstral-2512
      mistralai/mistral-large
      mistralai/mistral-large-2407
      mistralai/mistral-medium-3
      mistralai/mistral-medium-3.1
      mistralai/mistral-saba
      mistralai/mixtral-8x22b-instruct
      moonshotai/kimi-k2-0905
      nvidia/nemotron-3-nano-30b-a3b
      qwen/qwen3-235b-a22b-thinking-2507
      sao10k/l3.1-euryale-70b
      xiaomi/mimo-v2.5
      z-ai/glm-5-turbo
    ),
    venice: ~w(
      deepseek-v4-pro
      gemma-4-uncensored
      minimax-m25
      minimax-m27
      nvidia-nemotron-3-nano-30b-a3b
      qwen3-235b-a22b-thinking-2507
      z-ai-glm-5-turbo
      zai-org-glm-5
      zai-org-glm-5-1
    ),
    zai_coding_plan: ~w(
      glm-4.7
      glm-5-turbo
    ),
    zenmux: ~w(
      anthropic/claude-opus-4.1
      baidu/ernie-5.0-thinking-preview
      deepseek/deepseek-v3.2-exp
      google/gemini-2.5-pro
      inclusionai/llada2.1-flash
      inclusionai/ring-2.6-1t
      meta/llama-4-scout-17b-16e-instruct
      qwen/qwen3-coder-plus
      qwen/qwen3-max
      xiaomi/mimo-v2.5
      xiaomi/mimo-v2.5-pro
    )
  ]

  test "targets the checked-in evidence and reference artifacts" do
    assert ModelSupport.evidence_path() == Path.expand("priv/model_compat_scenarios.json")
    assert ModelSupport.reference_path() == Path.expand("guides/model-support.md")
    assert File.exists?(ReqLLM.Compatibility.Evidence.default_path())
  end

  test "checks the deterministic evidence and reference artifacts" do
    Mix.Task.reenable("req_llm.model_support")
    expected = ReqLLM.Compatibility.Evidence.load!(ModelSupport.evidence_path())

    loaded_resolver =
      LLMDB.Store.snapshot() |> with_historical_offers() |> ModelSupport.catalog_resolver()

    catalog_resolver = fn model_spec ->
      case get_in(expected, ["models", model_spec, "catalog_status"]) do
        "missing" -> {:error, :unknown_model}
        _status -> loaded_resolver.(model_spec)
      end
    end

    output =
      capture_io(fn ->
        ModelSupport.run(["--check"], catalog_resolver: catalog_resolver)
      end)

    assert output =~ "Compatibility evidence and support reference are current"
  end

  defp with_historical_offers(snapshot) do
    models =
      for {provider, ids} <- @historical_text_offers, id <- ids, reduce: snapshot.models_by_key do
        models ->
          Map.put_new(models, {provider, id}, %LLMDB.Model{
            provider: provider,
            id: id,
            capabilities: %{chat: true}
          })
      end

    %{snapshot | models_by_key: models}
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

  test "summarizes the checked-in evidence by support tier" do
    evidence = ReqLLM.Compatibility.Evidence.load!()
    output = capture_io(fn -> ModelSupport.run([]) end)

    assert output =~
             "Evidence schema #{evidence["schema_version"]} (#{evidence["generated_at"]})"

    assert output =~ "Recorded models: #{map_size(evidence["models"])}\n"

    counts =
      for tier <- ~w(First-class Best-effort Experimental Unsupported) do
        [_, count] = Regex.run(~r/^#{tier} surfaces: (\d+)$/m, output)
        String.to_integer(count)
      end

    assert Enum.sum(counts) > 0
  end

  test "a model without evidence is reported as experimental" do
    output = capture_io(fn -> ModelSupport.run(["--model", "nosuch:model"]) end)

    assert output == "nosuch:model: experimental (missing evidence)\n"
  end

  test "generate writes artifacts that check accepts until the reference is edited" do
    dir = Path.join(System.tmp_dir!(), "model_support_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "priv"))
    File.mkdir_p!(Path.join(dir, "guides"))
    File.cp!(ModelSupport.evidence_path(), Path.join(dir, "priv/model_compat_scenarios.json"))
    resolver = ModelSupport.catalog_resolver(LLMDB.Store.snapshot())
    task_opts = [catalog_resolver: resolver]

    File.cd!(dir, fn ->
      evidence_path = ModelSupport.evidence_path()
      reference_path = ModelSupport.reference_path()

      output = capture_io(fn -> ModelSupport.run(["--generate"], task_opts) end)
      assert output == "Generated #{evidence_path} and #{reference_path}\n"
      assert File.read!(reference_path) =~ ~r/\A# Model Support Evidence\n.*## Snapshot summary/s

      output = capture_io(fn -> ModelSupport.run(["--check"], task_opts) end)
      assert output =~ "Compatibility evidence and support reference are current"

      File.write!(reference_path, "edited\n", [:append])

      assert_raise Mix.Error,
                   "Compatibility evidence or support reference is not generated",
                   fn ->
                     ModelSupport.run(["--check"], task_opts)
                   end
    end)
  end

  test "the catalog resolver finds models by canonical id or alias" do
    resolver = ModelSupport.catalog_resolver(LLMDB.Store.snapshot())

    assert {:ok, %{id: "claude-haiku-4-5-20251001"}} = resolver.("anthropic:claude-haiku-4-5")
    assert {:ok, %{id: "gpt-4o-mini"}} = resolver.("openai:gpt-4o-mini")
    assert resolver.("nosuch:model") == {:error, :unknown_model}
  end

  test "rejects invalid options" do
    Mix.Task.reenable("req_llm.model_support")

    assert_raise Mix.Error, ~r/Invalid options/, fn ->
      ModelSupport.run(["--unknown"])
    end
  end
end

defmodule Mix.Tasks.ReqLlm.ModelSupportPackagedCatalogTest do
  @moduledoc """
  Builds the packaged catalog without installing it, so it runs async while the task
  tests above stay synchronous.
  """

  use ExUnit.Case, async: true

  alias Mix.Tasks.ReqLlm.ModelSupport

  test "refreshing without a resolver uses the packaged catalog" do
    evidence = ReqLLM.Compatibility.Evidence.load!(ModelSupport.evidence_path())
    stale = put_in(evidence, ["models", "openai:gpt-4o-mini", "catalog_status"], "missing")

    refreshed = ModelSupport.refresh_evidence(stale)

    assert get_in(refreshed, ["models", "openai:gpt-4o-mini", "catalog_status"]) == "present"
  end
end

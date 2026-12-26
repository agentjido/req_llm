defmodule Mix.Tasks.ReqLlm.ModelCompatTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ModelCompat
  alias Mix.Tasks.ReqLlm.ModelCompat.Report

  describe "scenarios_for_opts/2" do
    test "parses explicit scenario lists" do
      assert ModelCompat.scenarios_for_opts([scenario: "basic,usage"], :text) == [
               "basic",
               "usage"
             ]
    end

    test "expands capability groups" do
      assert ModelCompat.scenarios_for_opts([capability: "core"], :text) == [
               "basic",
               "usage",
               "token_limit"
             ]
    end

    test "expands specialty capability groups" do
      assert ModelCompat.scenarios_for_opts([capability: "image"], :image) == [
               "image_basic",
               "image_streaming",
               "image_transparent_background"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "speech"], :speech) == ["speech_basic"]

      assert ModelCompat.scenarios_for_opts([capability: "transcription"], :transcription) == [
               "transcription_basic"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "rerank"], :rerank) == ["rerank_basic"]
      assert ModelCompat.scenarios_for_opts([capability: "ocr"], :ocr) == ["ocr_basic"]
    end

    test "only selects supported decision inputs for each provider" do
      assert ModelCompat.scenarios_for_opts([capability: "evaluate"], :evaluate, :openrouter) ==
               ~w(evaluate_basic evaluate_negative evaluate_mixed)

      for provider <- [:openai, :google, :typesafe] do
        assert ModelCompat.scenarios_for_opts([capability: "evaluate"], :evaluate, provider) ==
                 ~w(evaluate_basic evaluate_negative evaluate_mixed evaluate_image)
      end
    end

    test "expands provider-specific capability groups" do
      assert ModelCompat.scenarios_for_opts([capability: "grounding"], :text) == [
               "grounding_basic",
               "grounding_with_context",
               "grounding_streaming"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "grounding_legacy"], :text) == [
               "grounding_legacy"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "web_search"], :text) == [
               "web_search_basic",
               "web_search_streaming",
               "x_search_streaming"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "web_fetch"], :text) == [
               "web_fetch_basic"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "logprobs"], :text) == [
               "logprobs_non_streaming"
             ]
    end

    test "deduplicates combined scenario and capability values" do
      assert ModelCompat.scenarios_for_opts([scenario: "basic", capability: "core"], :text) == [
               "basic",
               "usage",
               "token_limit"
             ]
    end

    test "preserves ordered operation-specific defaults" do
      assert ModelCompat.scenarios_for_opts([capability: "embedding"], :embedding) == [
               "embed_basic",
               "embed_usage",
               "embed_batch"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "core"], :text) == [
               "basic",
               "usage",
               "token_limit"
             ]
    end

    test "raises for unknown capabilities" do
      assert_raise Mix.Error, ~r/Unknown capability group/, fn ->
        ModelCompat.scenarios_for_opts([capability: "unknown"], :text)
      end
    end

    test "defaults to the text operation" do
      assert ModelCompat.scenarios_for_opts(capability: "core") == [
               "basic",
               "usage",
               "token_limit"
             ]
    end
  end

  describe "scenarios_for_opts/3" do
    test "restricts focused capability scenarios to applicable providers" do
      assert ModelCompat.scenarios_for_opts([capability: "web_fetch"], :text, :anthropic) == [
               "web_fetch_basic"
             ]

      assert ModelCompat.scenarios_for_opts([capability: "web_fetch"], :text, :openai) == []
    end

    test "excludes live-only integration scenarios from per-model compatibility runs" do
      assert ModelCompat.scenarios_for_opts([capability: "tool_id_compat"], :text, :openai) ==
               []

      assert ModelCompat.scenarios_for_opts(
               [capability: "tool_id_compat"],
               :text,
               :anthropic
             ) == []
    end

    test "preserves explicit scenario selection for compatibility" do
      assert ModelCompat.scenarios_for_opts(
               [scenario: "custom_scenario", capability: "web_fetch"],
               :text,
               :openai
             ) == ["custom_scenario"]
    end

    test "raises for unknown capabilities" do
      assert_raise Mix.Error, "Unknown capability group: unknown", fn ->
        ModelCompat.scenarios_for_opts([capability: "unknown"], :text, :openai)
      end
    end
  end

  describe "state_update?/1" do
    test "replay checks are read-only by default" do
      refute ModelCompat.state_update?([])
    end

    test "record and explicit update-state runs update state" do
      assert ModelCompat.state_update?(record: true)
      assert ModelCompat.state_update?(record_all: true)
      assert ModelCompat.state_update?(update_state: true)
    end
  end

  defp fixture_names!(dir, model, names) do
    path = Path.join([dir, "test/support/fixtures", model])
    File.mkdir_p!(path)
    for name <- names, do: File.touch!(Path.join(path, name <> ".json"))
  end

  describe "coverage_specs/3" do
    test "excludes historical Google models from broad replay and recording" do
      historical =
        for id <-
              ~w(gemini-2.0-flash gemini-2.0-flash-exp gemini-2.0-flash-lite gemini-2.5-flash gemini-2.5-pro),
            do: {:google, id}

      active = [{:google, "gemini-3.5-flash-lite"}, {:google, "gemini-pro-latest"}]

      for opts <- [[], [update_state: true], [record: true], [record_all: true]] do
        assert ModelCompat.coverage_specs(historical ++ active, "google:*", opts) == active
        assert ModelCompat.coverage_specs(historical, "*:*", opts) == []
      end

      for {:google, id} = pair <- historical do
        assert ModelCompat.coverage_specs([pair], "google:#{id}", []) == [pair]
      end
    end

    test "keeps non-retired models with fixtures for broad replay" do
      specs = [
        {:google, "gemini-3.1-flash-lite-preview"},
        {:google, "gemini-3.5-flash-lite"},
        {:google, "gemini-3.8-flash"}
      ]

      assert ModelCompat.coverage_specs(specs, "google:*", [], ~U[2026-10-15 00:00:00Z]) == [
               {:google, "gemini-3.5-flash-lite"}
             ]
    end

    @tag :tmp_dir
    test "broad replay excludes models starting on their retirement date", %{tmp_dir: dir} do
      fixture_names!(dir, "minimax/minimax_m2_5", ~w(basic))
      fixture_names!(dir, "minimax/minimax_m2_5_highspeed", ~w(basic))

      File.cd!(dir, fn ->
        specs = [{:minimax, "MiniMax-M2.5"}, {:minimax, "MiniMax-M2.5-highspeed"}]
        opts = [scenario: "basic"]

        assert ModelCompat.coverage_specs(
                 specs,
                 "minimax:MiniMax-M2.5*",
                 opts,
                 ~U[2026-11-17 23:59:59Z]
               ) ==
                 specs

        assert ModelCompat.coverage_specs(
                 specs,
                 "minimax:MiniMax-M2.5*",
                 opts,
                 ~U[2026-11-18 00:00:00Z]
               ) ==
                 []
      end)
    end

    test "exact replay and both recording modes still select models past their retirement date" do
      specs = [{:minimax, "MiniMax-M2.5"}]
      now = ~U[2026-11-18 00:00:00Z]

      assert ModelCompat.coverage_specs(specs, "minimax:MiniMax-M2.5", [], now) == specs
      assert ModelCompat.coverage_specs(specs, "minimax:*", [record: true], now) == specs
      assert ModelCompat.coverage_specs(specs, "minimax:*", [record_all: true], now) == specs
    end

    test "keeps exact selections so missing fixtures fail clearly" do
      specs = [{:google, "gemini-3.8-flash"}]

      assert ModelCompat.coverage_specs(specs, "google:gemini-3.8-flash", []) == specs
    end

    test "keeps other models during recording even when they lack fixtures" do
      specs = [
        {:google, "gemini-3.5-flash-lite"},
        {:google, "gemini-3.8-flash"}
      ]

      assert ModelCompat.coverage_specs(specs, "google:*", record: true) == specs
    end

    test "skips models whose fixtures cover no complete scenario contract" do
      specs = [
        {:openai, "gpt-4o-mini"},
        {:openai, "text-embedding-3-small"}
      ]

      assert ModelCompat.coverage_specs(specs, "openai:*", []) == [{:openai, "gpt-4o-mini"}]

      assert ModelCompat.coverage_specs(specs, "openai:*", scenario: "basic") == specs
    end

    test "filters broad replay when state updates are enabled" do
      specs = [
        {:google, "gemini-3.5-flash-lite"},
        {:google, "gemini-3.8-flash"}
      ]

      now = ~U[2026-10-15 00:00:00Z]

      assert ModelCompat.coverage_specs(specs, "google:*", [update_state: true], now) == [
               {:google, "gemini-3.5-flash-lite"}
             ]
    end

    test "a sample run without a spec is filtered like a broad replay" do
      specs = [{:google, "gemini-2.5-pro"}, {:openai, "gpt-4o-mini"}, {:openai, "gpt-unknown"}]

      assert ModelCompat.coverage_specs(specs, nil, []) == [{:openai, "gpt-4o-mini"}]
    end

    test "the all operation keeps recorded models without a text scenario contract" do
      specs = [{:openai, "text-embedding-3-small"}]

      assert ModelCompat.coverage_specs(specs, "openai:*", []) == []
      assert ModelCompat.coverage_specs(specs, "openai:*", type: "all") == specs
    end
  end

  describe "available_scenarios_for/3" do
    test "all three Gemini Pro routes have complete text recordings" do
      expected = ~w(
        basic usage token_limit context_append streaming
        tool_none tool_multi tool_round_trip object_basic object_streaming reasoning
      )

      for model <- ~w(gemini-pro-latest gemini-3.1-pro-preview gemini-3.1-pro-preview-customtools) do
        assert ModelCompat.available_scenarios_for(:google, model, :text) == expected
      end
    end

    @tag :tmp_dir
    test "returns only scenarios with complete fixture contracts", %{tmp_dir: dir} do
      fixture_names!(
        dir,
        "google/gemini_2_0_flash_exp",
        ~w(basic usage streaming no_tool multi_tool reasoning_basic context_append_1)
      )

      File.cd!(dir, fn ->
        scenarios =
          ModelCompat.available_scenarios_for(:google, "gemini-2.0-flash-exp", :text)

        assert scenarios == ~w(basic usage streaming tool_none tool_multi)
        refute "object_basic" in scenarios
        refute "reasoning" in scenarios
      end)
    end

    test "returns no scenarios for models with only special-purpose fixtures" do
      assert ModelCompat.available_scenarios_for(:openai, "text-embedding-3-small", :text) == []

      assert "embed_basic" in ModelCompat.available_scenarios_for(
               :openai,
               "text-embedding-3-small",
               :embedding
             )
    end
  end

  describe "missing_replay_scenarios/3" do
    test "keeps rejected recordings out of compatibility results" do
      assert ModelCompat.missing_replay_scenarios(:google, "gemini-2.0-flash-exp", [
               "basic",
               "token_limit"
             ]) == ["basic", "token_limit"]

      assert ModelCompat.missing_replay_scenarios(:openai, "gpt-4o-mini", [
               "basic",
               "token_limit"
             ]) == ["token_limit"]
    end

    test "rejects a scenario whose fixture contract belongs to a different StepFun model" do
      assert ModelCompat.missing_replay_scenarios(
               :stepfun_ai,
               "stepaudio-3-chat-preview",
               ["basic"]
             ) == ["basic"]

      assert ModelCompat.missing_replay_scenarios(:stepfun_ai, "step-3.5-flash", ["basic"]) ==
               []
    end

    test "reports unknown scenarios and scenarios owned by other providers as missing" do
      assert ModelCompat.missing_replay_scenarios(:openai, "gpt-4o-mini", [
               "not_a_scenario",
               "web_fetch_basic",
               "basic"
             ]) == ["not_a_scenario", "web_fetch_basic"]
    end
  end

  describe "no_replay_scenarios_result/3" do
    test "reports a planning failure without running the suite" do
      {result, output} =
        ExUnit.CaptureIO.with_io(fn ->
          ModelCompat.no_replay_scenarios_result(:openai, "text-embedding-3-small", :text)
        end)

      assert output =~ "Skipping openai:text-embedding-3-small (text)"

      assert result.status == :fail
      assert result.total == 0
      assert result.failure_layer == "planning"
      assert result.error =~ "No replayable text compatibility scenarios"
    end
  end

  describe "test_args_for/3" do
    test "routes generic text scenarios to comprehensive tests" do
      assert ModelCompat.test_args_for(:google, :text, "basic") == [
               "test",
               "test/coverage/google/comprehensive_test.exs",
               "--only",
               "scenario:basic"
             ]
    end

    test "routes Google-specific scenarios to focused test files" do
      assert ModelCompat.test_args_for(:google, :text, "grounding_basic") == [
               "test",
               "test/coverage/google/grounding_test.exs",
               "--only",
               "scenario:grounding_basic"
             ]

      assert ModelCompat.test_args_for(:google, :text, "multimodal_tool_result") == [
               "test",
               "test/coverage/google/multimodal_tool_result_test.exs",
               "--only",
               "scenario:multimodal_tool_result"
             ]
    end

    test "routes xAI-specific scenarios to focused test files" do
      assert ModelCompat.test_args_for(:xai, :text, "web_search_basic") == [
               "test",
               "test/coverage/xai/web_search_test.exs",
               "--only",
               "scenario:web_search_basic"
             ]

      assert ModelCompat.test_args_for(:xai, :text, "object_streaming_json_schema") == [
               "test",
               "test/coverage/xai/streaming_structured_output_test.exs",
               "--only",
               "scenario:object_streaming_json_schema"
             ]
    end

    test "routes consolidated focused scenarios through the catalog" do
      assert ModelCompat.test_args_for(:openai, :text, "logprobs_non_streaming") == [
               "test",
               "test/coverage/openai/logprobs_test.exs",
               "--only",
               "scenario:logprobs_non_streaming"
             ]

      assert ModelCompat.test_args_for(:anthropic, :text, "web_fetch_basic") == [
               "test",
               "test/coverage/anthropic/web_fetch_test.exs",
               "--only",
               "scenario:web_fetch_basic"
             ]

      assert ModelCompat.test_args_for(:azure, :text, "object_streaming_claude_auto") == [
               "test",
               "test/coverage/azure/streaming_structured_output_test.exs",
               "--only",
               "scenario:object_streaming_claude_auto"
             ]
    end

    test "routes providers whose suites live outside the default layout" do
      assert ModelCompat.test_args_for(:google_vertex, :text, "basic") == [
               "test",
               "test/coverage/google_vertex_gemini/comprehensive_test.exs",
               "--only",
               "scenario:basic"
             ]

      assert ModelCompat.test_args_for(:stepfun_ai, :text, "basic") == [
               "test",
               "test/coverage/stepfun_ai/api_test.exs",
               "--only",
               "scenario:basic"
             ]
    end

    test "preserves operation-specific and unknown explicit scenario fallback routes" do
      assert ModelCompat.test_args_for(:openai, :embedding) == [
               "test",
               "test/coverage/openai/embedding_test.exs",
               "--only",
               "provider:openai"
             ]

      assert ModelCompat.test_args_for(:anthropic, :text, "custom_scenario") == [
               "test",
               "test/coverage/anthropic/comprehensive_test.exs",
               "--only",
               "scenario:custom_scenario"
             ]
    end

    test "routes catalog-only providers to the shared gateway suite" do
      expected = [
        "test",
        "test/coverage/catalog_gateway/comprehensive_test.exs",
        "--only",
        "provider:llmapi"
      ]

      assert ModelCompat.test_args_for(:llmapi, :text) == expected
      assert ModelCompat.test_args_for("llmapi", :all) == expected
    end
  end

  describe "parse_exunit_summary/1" do
    test "parses default ExUnit summaries" do
      assert ModelCompat.parse_exunit_summary("10 tests, 0 failures") == {10, 0, 10}
      assert ModelCompat.parse_exunit_summary("10 tests, 2 failures") == {8, 2, 10}
    end

    test "parses result formatter summaries" do
      assert ModelCompat.parse_exunit_summary("Result: 1 passed, 9 excluded") == {1, 0, 1}
      assert ModelCompat.parse_exunit_summary("Result: 0/1 passed, 9 excluded") == {0, 1, 1}
    end
  end

  describe "parse_test_result/5" do
    test "rejects successful ExUnit exits that execute no matching tests" do
      result =
        ModelCompat.parse_test_result(
          :openai,
          "gpt-4o-mini",
          "0 tests, 0 failures",
          0,
          "missing"
        )

      assert result.status == :fail
      assert result.total == 0
      assert result.error == "No matching compatibility tests executed"
      assert result.failure_layer == "planning"
    end

    test "accepts successful invocations that execute a matching test" do
      result =
        ModelCompat.parse_test_result(
          :openai,
          "gpt-4o-mini",
          "1 test, 0 failures",
          0,
          "basic"
        )

      assert result.status == :pass
      assert result.total == 1
      assert result.error == nil
      assert result.failure_layer == nil
      assert result.fixtures == ["basic"]
    end

    test "preserves fixture names emitted by the test run" do
      result =
        ModelCompat.parse_test_result(
          :openai,
          "gpt-4o-mini",
          "[Fixture] promoted: name=custom\n1 test, 0 failures",
          0,
          "basic"
        )

      assert result.fixtures == ["custom"]
    end

    test "keeps the first two failure lines and the fixtures of every requested scenario" do
      output = """
      [Fixture] step: replay without a name
        1) test basic (CoverageTest)
           ** (RuntimeError) provider returned no choices
           code: assert response
           FAILED scenario basic
           expected later line
      1 test, 1 failure
      """

      result =
        ModelCompat.parse_test_result(:openai, "gpt-4o-mini", output, 2, [
          "basic",
          "usage",
          "not_a_scenario"
        ])

      assert result.status == :fail
      assert {result.passed, result.failed, result.total} == {0, 1, 1}

      assert result.error ==
               "     ** (RuntimeError) provider returned no choices\n     FAILED scenario basic"

      assert result.fixtures == ["basic", "usage"]
    end

    test "treats output without an ExUnit summary as one failed test" do
      output = """
      == Compilation error in file test/coverage/openai/comprehensive_test.exs ==
      ** (CompileError) cannot compile module
      """

      assert ModelCompat.parse_exunit_summary(output) == {0, 1, 1}

      result = ModelCompat.parse_test_result(:openai, "gpt-4o-mini", output, 1, nil)

      assert result.status == :fail
      assert result.error == "** (CompileError) cannot compile module"
      assert result.fixtures == []
    end

    test "truncates long failure text" do
      output = "** (RuntimeError) " <> String.duplicate("x", 300) <> "\n1 test, 1 failure"

      result = ModelCompat.parse_test_result(:openai, "gpt-4o-mini", output, 2, "basic")

      assert String.length(result.error) == 121
      assert String.starts_with?(result.error, "** (RuntimeError) xxx")
    end
  end

  describe "support_operation/2" do
    test "normalizes inferred model types for all-operation discovery" do
      assert ModelCompat.support_operation(%{"type" => "text"}, :all) == :text
      assert ModelCompat.support_operation(%{"type" => "embedding"}, :all) == :embedding
      assert ModelCompat.support_operation(%{"type" => "unknown"}, :all) == :unknown
    end

    test "preserves an explicitly selected operation" do
      assert ModelCompat.support_operation(%{"type" => "embedding"}, :text) == :text
    end
  end

  describe "compatibility reports" do
    @now ~U[2026-10-15 00:00:00Z]

    test "status lists implemented providers and keeps the full registry in the overall total" do
      registry = %{
        openai: [
          %{"id" => "missing"},
          %{"id" => "excluded", "tier" => "flagship"},
          %{"id" => "failed", "tier" => "experimental"},
          %{"id" => "ready", "tier" => "fast"}
        ],
        google: [],
        unsupported: [%{"id" => "other"}]
      }

      statuses = %{
        "openai:ready" => "pass",
        "openai:failed" => "fail",
        "openai:excluded" => "excluded"
      }

      output =
        capture_io(fn -> Report.status(registry, MapSet.new([:openai, :google]), statuses) end)

      assert output =~ "1 pass, 1 fail, 1 excluded, 1 untested | 25.0% coverage"
      assert output =~ "Overall Coverage: 1/5 models validated (20.0%)"
      refute output =~ "Google"
      refute output =~ "Unsupported"
    end

    test "the summary omits skipped models and preserves a failure with its explanation" do
      results = [
        result(:openai, "z", :fail, error: "invalid transcript"),
        result(:google, "skipped", :skipped),
        result(:openai, "a", :pass, fixtures: ["basic", "usage"])
      ]

      output = capture_io(fn -> assert Report.summary(results, 1_500) == :error end)
      assert output =~ ~r/PASS a.*fixtures: basic, usage.*FAIL z.*invalid transcript/s
      assert output =~ "Coverage: 1/2 passing (50.0%)"
      assert output =~ "in 1.5s"
      refute output =~ "skipped"

      output = capture_io(fn -> assert Report.summary([Enum.at(results, 1)], 0) == :ok end)
      refute output =~ "Coverage:"
    end

    test "historical fixtures cannot inflate active coverage or hide a failed explicit check" do
      models = [{:google, "gemini-2.5-pro"}, {:google, "gemini-pro-latest"}]
      statuses = %{"google:gemini-2.5-pro" => "pass"}
      results = [result(:google, "gemini-2.5-pro", :fail, error: "missing turn")]

      output =
        capture_io(fn -> assert Report.enhanced(models, results, statuses, 0, @now) == :error end)

      assert output =~ ~r/HISTORICAL \(1\).*gemini-2\.5-pro.*missing turn/s
      assert output =~ "Summary: 0/1 active models tested"
      assert output =~ "Overall Coverage: 0/1 active models passing"
    end

    test "an explicit run takes precedence over saved passes and excludes retired models from totals" do
      models = [
        {:google, "gemini-3.1-flash-lite-preview"},
        {:google, "gemini-2.5-flash-lite"},
        {:openai, "gpt-4o-mini"},
        {:openai, "missing"}
      ]

      results = [
        result(:google, "gemini-3.1-flash-lite-preview", :pass),
        result(:google, "gemini-2.5-flash-lite", :fail, error: "wrong usage"),
        result(:openai, "gpt-4o-mini", :pass, fixtures: ["basic"], last_checked: "2026-10-14")
      ]

      output =
        capture_io(fn ->
          statuses = %{"google:gemini-2.5-flash-lite" => "pass"}
          assert Report.enhanced(models, results, statuses, 500, @now) == :error
        end)

      assert output =~ ~r/FAILING FIXTURES \(1\).*gemini-2\.5-flash-lite.*wrong usage/s
      assert output =~ ~r/RETIRED \(1\).*gemini-3\.1-flash-lite-preview/s
      assert output =~ ~r/UNTESTED \(1\).*missing/s
      assert output =~ "fixtures: 1 (basic) | last tested: 2026-10-14"
      assert output =~ "Overall Coverage: 1/3 active models passing (33.3%)"
    end

    test "a saved fixture can pass in the provider list without counting as a new test" do
      models = [{:openai, "gpt-4o-mini"}, {:openai, "gpt-4o"}]
      statuses = %{"openai:gpt-4o-mini" => "pass", "openai:gpt-4o" => "fail"}

      output = capture_io(fn -> assert Report.enhanced(models, [], statuses, 0, @now) == :ok end)
      assert output =~ ~r/PASSING FIXTURES \(1\).*gpt-4o-mini/s
      assert output =~ "Summary: 1/2 active models tested (50.0% coverage)"
      assert output =~ "Overall Coverage: 0/2 active models passing"
    end
  end

  defp result(provider, id, status, opts \\ []) do
    Map.merge(
      %{provider: provider, model_id: id, status: status, fixtures: [], error: nil},
      Map.new(opts)
    )
  end

  describe "run/1" do
    test "shows saved compatibility status without testing models when no selector is given" do
      output = capture_io(fn -> ModelCompat.run([]) end)
      assert output =~ "Model Coverage Status"
      assert output =~ ~r/Overall Coverage: \d+\/\d+ models validated/
      refute output =~ "Testing "
    end

    test "lists support for the selected sample without running the provider suite" do
      previous = Application.fetch_env!(:req_llm, :sample_text_models)
      on_exit(fn -> Application.put_env(:req_llm, :sample_text_models, previous) end)
      Application.put_env(:req_llm, :sample_text_models, ["openai:gpt-4o-mini"])

      output =
        capture_io(fn ->
          ModelCompat.run(["--available", "--sample", "--type", "text", "--support-tiers"])
        end)

      assert output =~ "Sample Models"
      assert output =~ "OpenAI"
      assert output =~ ~r/gpt-4o-mini[^\n]*\[support: \w+\]/
      assert length(Regex.scan(~r/\[support:/, output)) == 1
      refute output =~ "Anthropic"
    end

    test "raises clearly for unknown operation types" do
      Mix.Task.reenable("req_llm.model_compat")

      assert_raise Mix.Error, ~r/Unknown operation type: "not-real"/, fn ->
        ModelCompat.run(["--available", "--type", "not-real"])
      end
    end
  end
end

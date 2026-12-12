defmodule Mix.Tasks.ReqLlm.ModelCompatTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.ReqLlm.ModelCompat

  setup_all do
    if ReqLLM.Test.CatalogFixture.installed_models?() do
      models = [
        %{provider: :google, id: "gemini-2.5-flash", capabilities: %{chat: true}},
        %{provider: :openai, id: "gpt-4o-mini", capabilities: %{chat: true}}
      ]

      retiring =
        for id <- ["MiniMax-M2.5", "MiniMax-M2.5-highspeed"] do
          %{
            provider: :minimax,
            id: id,
            capabilities: %{chat: true},
            lifecycle: %{status: "deprecated", retires_at: "2026-11-18T00:00:00Z"}
          }
        end

      ReqLLM.Test.CatalogFixture.install!(
        :req_llm_replay_fixtures,
        Enum.reject(models ++ retiring, &LLMDB.allowed?({&1.provider, &1.id}))
      )
    end

    :ok
  end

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

  describe "coverage_specs/3" do
    test "keeps non-retired models with fixtures for broad replay" do
      specs = [
        {:google, "gemini-2.0-flash"},
        {:google, "gemini-2.5-flash"},
        {:google, "gemini-3.8-flash"}
      ]

      assert ModelCompat.coverage_specs(specs, "google:*", [], ~U[2026-10-15 00:00:00Z]) == [
               {:google, "gemini-2.5-flash"}
             ]
    end

    @retirement ~U[2026-11-18 00:00:00Z]

    test "broad replay excludes models starting on their retirement date" do
      specs = [{:minimax, "MiniMax-M2.5"}, {:minimax, "MiniMax-M2.5-highspeed"}]
      opts = [scenario: "basic"]

      assert ModelCompat.coverage_specs(
               specs,
               "minimax:MiniMax-M2.5*",
               opts,
               DateTime.add(@retirement, -1, :second)
             ) ==
               specs

      assert ModelCompat.coverage_specs(
               specs,
               "minimax:MiniMax-M2.5*",
               opts,
               @retirement
             ) ==
               []
    end

    test "exact replay and both recording modes still select models past their retirement date" do
      specs = [{:minimax, "MiniMax-M2.5"}]
      now = @retirement

      assert ModelCompat.coverage_specs(specs, "minimax:MiniMax-M2.5", [], now) == specs
      assert ModelCompat.coverage_specs(specs, "minimax:*", [record: true], now) == specs
      assert ModelCompat.coverage_specs(specs, "minimax:*", [record_all: true], now) == specs
    end

    test "keeps exact selections so missing fixtures fail clearly" do
      specs = [{:google, "gemini-3.8-flash"}]

      assert ModelCompat.coverage_specs(specs, "google:gemini-3.8-flash", []) == specs
    end

    test "keeps all selections during recording" do
      specs = [
        {:google, "gemini-2.0-flash"},
        {:google, "gemini-3.8-flash"}
      ]

      assert ModelCompat.coverage_specs(specs, "google:*", record: true) == specs
    end

    test "skips models whose fixtures cover no complete scenario contract" do
      specs = [
        {:openai, "gpt-4o-mini"},
        {:openai, "gpt-6-luna"}
      ]

      assert ModelCompat.coverage_specs(specs, "openai:*", []) == [{:openai, "gpt-4o-mini"}]

      assert ModelCompat.coverage_specs(specs, "openai:*", scenario: "basic") == specs
    end

    test "filters broad replay when state updates are enabled" do
      specs = [
        {:google, "gemini-2.5-flash"},
        {:google, "gemini-3.8-flash"}
      ]

      now = ~U[2026-10-15 00:00:00Z]

      assert ModelCompat.coverage_specs(specs, "google:*", [update_state: true], now) == [
               {:google, "gemini-2.5-flash"}
             ]
    end
  end

  describe "available_scenarios_for/3" do
    test "returns only scenarios with complete fixture contracts" do
      scenarios =
        ModelCompat.available_scenarios_for(:google, "gemini-pro-latest", :text)

      assert scenarios == ["basic", "usage", "token_limit", "context_append", "streaming"]
      refute "object_basic" in scenarios
      refute "reasoning" in scenarios
    end

    test "returns no scenarios for models with only special-purpose fixtures" do
      assert ModelCompat.available_scenarios_for(:openai, "gpt-6-luna", :text) == []
    end
  end

  describe "missing_replay_scenarios/3" do
    test "rejects a scenario whose fixture contract belongs to a different StepFun model" do
      assert ModelCompat.missing_replay_scenarios(
               :stepfun_ai,
               "stepaudio-3-chat-preview",
               ["basic"]
             ) == ["basic"]

      assert ModelCompat.missing_replay_scenarios(:stepfun_ai, "step-3.5-flash", ["basic"]) ==
               []
    end
  end

  describe "no_replay_scenarios_result/3" do
    test "reports a planning failure without running the suite" do
      {result, output} =
        ExUnit.CaptureIO.with_io(fn ->
          ModelCompat.no_replay_scenarios_result(:openai, "gpt-6-luna", :text)
        end)

      assert output =~ "Skipping openai:gpt-6-luna (text)"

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
      result = parse_result("0 tests, 0 failures", 0, "missing")

      assert result.status == :fail
      assert result.total == 0
      assert result.error == "No matching compatibility tests executed"
      assert result.failure_layer == "planning"
    end

    test "accepts successful invocations that execute a matching test" do
      result = parse_result("1 test, 0 failures", 0, "basic")

      assert result.status == :pass
      assert result.total == 1
      assert result.error == nil
      assert result.failure_layer == nil
      assert result.fixtures == ["basic"]
    end

    test "rejects a nonzero exit even with a passing summary" do
      result = parse_result("1 test, 0 failures\n** Error after tests", 1, "basic")
      assert result.status == :fail
      assert result.total == 1
      assert result.error == "** Error after tests"
    end

    test "preserves fixture names emitted by the test run" do
      result = parse_result("[Fixture] promoted: name=custom\n1 test, 0 failures", 0, "basic")

      assert result.fixtures == ["custom"]
    end
  end

  defp parse_result(output, exit_code, scenario) do
    ModelCompat.parse_test_result(:openai, "gpt-4o-mini", output, exit_code, scenario)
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

  describe "run/1" do
    test "raises clearly for unknown operation types" do
      assert_raise Mix.Error, ~r/Unknown operation type: "not-real"/, fn ->
        ModelCompat.run(["--available", "--type", "not-real"])
      end
    end
  end
end

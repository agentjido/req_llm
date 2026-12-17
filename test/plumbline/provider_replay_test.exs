if Version.match?(System.version(), "~> 1.20") do
  Code.require_file("../../checks/provider_replay.exs", __DIR__)

  defmodule ReqLLM.Checks.ProviderReplayTest do
    use ExUnit.Case, async: true

    alias Plumbline.Contract.{Context, Execution}
    alias ReqLLM.Checks.ProviderReplay

    @suite "test/coverage/anthropic/streaming_structured_output_test.exs"
    @auto "object_streaming_auto"
    @strict "object_streaming_tool_strict"

    setup do
      {:ok, spec} = ProviderReplay.plan(Context.current(), [])
      %{spec: spec}
    end

    test "the replay command overrides live, recording and model selection settings", %{
      spec: spec
    } do
      env = Map.new(spec.env)

      assert %{
               "MIX_ENV" => "test",
               "LIVE" => nil,
               "REQ_LLM_FIXTURES_MODE" => "replay",
               "REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK" => "0",
               "REQ_LLM_FIXTURE_REPLAY_ROOT" => nil,
               "REQ_LLM_MODELS" => nil,
               "REQ_LLM_RESPONSES_MODEL" => nil
             } = env

      assert Enum.filter(spec.args, &String.ends_with?(&1, "_test.exs")) ==
               Enum.sort(Map.keys(spec.settings.minimum))
    end

    test "a second strict pass cannot replace the auto case with tools", %{spec: spec} do
      assert spec.settings.minimum[@suite][@auto] == 2
      minimum = %{@suite => %{@auto => 2, @strict => 1}}
      check = %{spec | settings: %{minimum: minimum}}

      assert {:ok, %{metrics: %{replays: 3, scenarios: 2, suites: 1}}} =
               decode(check, [@auto, @strict, @auto])

      assert {:error, message} = decode(check, [@auto, @strict, @strict])
      assert message =~ @suite
      assert message =~ "object_streaming_auto expected at least 2, got 1"
      assert {:error, _} = decode(check, [@auto, @auto, @strict, nil])
    end

    defp decode(spec, scenarios) do
      rows =
        for {scenario, id} <- Enum.with_index(scenarios) do
          row = %{file: @suite, scenario: scenario, status: "pass", id: to_string(id)}
          "PLUMBLINE_TEST " <> JSON.encode!(row)
        end

      output = Enum.join(rows ++ ["PLUMBLINE_SUITE #{length(rows)}"], "\n")
      ProviderReplay.decode(spec, %Execution{exit_code: 0, output: output})
    end
  end
end

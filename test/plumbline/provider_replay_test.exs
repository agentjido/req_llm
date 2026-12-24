if Version.match?(System.version(), "~> 1.20") do
  Code.require_file("../../checks/provider_replay.exs", __DIR__)

  defmodule ReqLLM.Checks.ProviderReplayTest do
    use ExUnit.Case, async: true

    alias ReqLLM.Checks.ProviderReplay

    @suite "test/coverage/anthropic/streaming_structured_output_test.exs"
    @auto "object_streaming_auto"
    @strict "object_streaming_tool_strict"

    test "the replay command overrides live, recording and model selection settings" do
      env = Map.new(ProviderReplay.env())

      assert %{
               "MIX_ENV" => "test",
               "REQ_LLM_REPLAY_EVIDENCE" => "1",
               "LIVE" => nil,
               "REQ_LLM_FIXTURES_MODE" => "replay",
               "REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK" => "0",
               "REQ_LLM_FIXTURE_REPLAY_ROOT" => nil,
               "REQ_LLM_MODELS" => nil,
               "REQ_LLM_RESPONSES_MODEL" => nil
             } = env

      assert Enum.filter(ProviderReplay.args(), &String.ends_with?(&1, "_test.exs")) ==
               Enum.sort(Map.keys(ProviderReplay.settings().minimum))

      assert %{rule: %{min: 13}, required: true} = ProviderReplay.check()
    end

    test "a second strict pass cannot replace the auto case with tools" do
      assert ProviderReplay.settings().minimum[@suite][@auto] == 2
      settings = %{minimum: %{@suite => %{@auto => 2, @strict => 1}}, fixtures: []}

      assert {:ok, %{"provider_replay" => 3}} = decode(settings, [@auto, @strict, @auto])

      assert {:error, message} = decode(settings, [@auto, @strict, @strict])
      assert message =~ @suite
      assert message =~ "object_streaming_auto expected at least 2, got 1"
      assert {:error, _} = decode(settings, [@auto, @auto, @strict, nil])
    end

    test "a failed case or a failed run cannot pass" do
      settings = %{minimum: %{@suite => %{@auto => 1}}, fixtures: []}

      assert {:error, _} = decode(settings, [@auto, {@auto, "failed"}])
      assert {:error, message} = decode(settings, [@auto], [], 2)
      assert message =~ "status 2"
      assert {:error, _} = ProviderReplay.decode("REQ_LLM_REPLAY x", 0, settings)
    end

    test "a second replay cannot substitute for the other fixture" do
      basic = "anthropic/object_streaming_auto"
      tools = "anthropic/object_streaming_auto_with_tools"
      settings = %{minimum: %{@suite => %{@auto => 2}}, fixtures: [basic, tools]}

      for observed <- [[basic, basic], [basic, "xai/object_streaming_auto_with_tools"], []] do
        assert {:error, reason} = decode(settings, [@auto, @auto], observed)
        assert reason =~ tools
      end

      fixtures = ProviderReplay.settings().fixtures
      assert length(fixtures) == 18
      assert tools in fixtures

      assert {:ok, %{"provider_replay" => 2}} =
               decode(settings, [@auto, @auto], [basic, tools, basic])
    end

    defp decode(settings, scenarios, fixtures \\ [], code \\ 0) do
      cases =
        for {scenario, id} <- Enum.with_index(scenarios) do
          {scenario, outcome} =
            case scenario do
              {name, outcome} -> {name, outcome}
              name -> {name, "passed"}
            end

          tags = if scenario, do: %{"scenario" => scenario}, else: %{}

          %{
            module: "Replay",
            name: "case #{id}",
            file: @suite,
            line: id + 1,
            tags: tags,
            outcome: outcome
          }
        end

      reads = Enum.map(fixtures, &("REQ_LLM_REPLAY " <> &1))
      events = "PLUMBLINE_EXUNIT " <> JSON.encode!(%{total: length(cases), cases: cases})
      ProviderReplay.decode(Enum.join(reads ++ [events], "\n"), code, settings)
    end
  end
end

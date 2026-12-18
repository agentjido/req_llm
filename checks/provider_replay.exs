defmodule ReqLLM.Checks.ProviderReplay do
  @moduledoc false
  @behaviour Plumbline.Plugin

  alias Plumbline.Contract.{Context, Execution, Observation, Spec}
  alias Plumbline.Plugins.TestEvidence
  alias ReqLLM.Compatibility.ScenarioCatalog

  @minimum %{
    "test/coverage/anthropic/streaming_structured_output_test.exs" => %{
      "object_streaming_json_schema" => 1,
      "object_streaming_tool_strict" => 1,
      "object_streaming_auto" => 2
    },
    "test/coverage/google/multimodal_tool_result_test.exs" => %{"multimodal_tool_result" => 1},
    "test/coverage/openai/image_options_test.exs" => %{"image_transparent_background" => 1},
    "test/coverage/openai/responses_context_test.exs" => %{
      "reasoning_summary" => 2,
      "reasoning_context" => 1,
      "compaction_manual" => 1,
      "compaction_previous_response" => 1,
      "compaction_server_side" => 2
    }
  }

  @impl true
  @spec plan(Context.t(), keyword()) :: {:ok, Spec.t()}
  def plan(context, []) do
    unless Context.load_module?(context, ScenarioCatalog) do
      Mix.raise("Run mix compile before checking provider replays.")
    end

    {:ok,
     %Spec{
       args:
         ~w(test --seed 0 --include coverage --formatter Plumbline.TestEvents.All) ++
           Enum.sort(Map.keys(@minimum)),
       description: "Replay recorded structured output, tool, image and context requests.",
       env: [
         {"MIX_ENV", "test"},
         {"REQ_LLM_REPLAY_EVIDENCE", "1"},
         {"LIVE", nil},
         {"REQ_LLM_FIXTURES_MODE", "replay"},
         {"REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK", "0"},
         {"REQ_LLM_FIXTURE_REPLAY_ROOT", nil},
         {"REQ_LLM_BILLING_MODE", "replay"},
         {"REQ_LLM_BILLING_RUN", nil},
         {"REQ_LLM_MODELS", nil},
         {"REQ_LLM_RESPONSES_MODEL", nil},
         {"REQ_LLM_SAMPLE", nil},
         {"REQ_LLM_EXCLUDE", nil},
         {"PLUMBLINE_BASE_LOCK", nil}
       ],
       inputs: [path: "checks/provider_replay.exs"],
       settings: %{minimum: @minimum, fixtures: required_fixtures(ScenarioCatalog)},
       output: :capture
     }}
  end

  defp required_fixtures(catalog) do
    fixtures =
      for {"test/coverage/" <> suite, scenarios} <- @minimum,
          {scenario, _} <- scenarios,
          name <- catalog.fixtures(scenario) do
        Path.join(Path.dirname(suite), name)
      end

    Enum.sort(fixtures)
  end

  @impl true
  @spec decode(Spec.t(), Execution.t()) :: {:ok, Observation.t()} | {:error, String.t()}
  def decode(spec, %{output: output, exit_code: code}) do
    with {:ok, tests} <- TestEvidence.events(output, code) do
      reads =
        for "REQ_LLM_REPLAY " <> key <- String.split(output, "\n"), into: MapSet.new(), do: key

      check(tests, reads, spec.settings)
    end
  end

  defp check(tests, reads, %{minimum: minimum, fixtures: fixtures}) do
    passed =
      for %{"status" => "pass", "file" => file, "scenario" => scenario} <- tests,
          get_in(minimum, [file, scenario]),
          do: {file, scenario}

    counts = Enum.frequencies(passed)

    missing =
      for {file, scenarios} <- minimum,
          {scenario, limit} <- scenarios,
          actual = Map.get(counts, {file, scenario}, 0),
          actual < limit,
          do: "#{file} #{scenario} expected at least #{limit}, got #{actual}"

    unread = Enum.reject(fixtures, &MapSet.member?(reads, &1))

    cond do
      missing != [] ->
        {:error, Enum.join(Enum.sort(missing), "\n")}

      length(tests) != length(passed) ->
        {:error, "A replay failed, did not run or has an unexpected suite or scenario."}

      unread != [] ->
        {:error, "Missing replay fixtures: " <> Enum.join(unread, ", ")}

      true ->
        {:ok,
         %Observation{
           metrics: %{
             replays: length(passed),
             scenarios: map_size(counts),
             suites: map_size(minimum),
             fixtures: length(fixtures)
           }
         }}
    end
  end
end

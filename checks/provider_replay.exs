defmodule ReqLLM.Checks.ProviderReplay do
  @moduledoc false
  @behaviour Plumbline.Plugin

  alias Plumbline.Contract.{Context, Execution, Observation, Spec}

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
  def plan(_context, []) do
    {:ok,
     %Spec{
       args:
         ~w(test --seed 0 --include coverage --formatter Plumbline.TestEvents.All) ++
           Enum.sort(Map.keys(@minimum)),
       description: "Replay recorded structured output, tool, image and context requests.",
       env: [
         {"MIX_ENV", "test"},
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
       settings: %{minimum: @minimum},
       output: :capture
     }}
  end

  @impl true
  @spec decode(Spec.t(), Execution.t()) :: {:ok, Observation.t()} | {:error, String.t()}
  def decode(spec, %{output: output}) do
    lines =
      String.split(output, "\n")
      |> Enum.filter(&String.starts_with?(&1, ~w(PLUMBLINE_TEST PLUMBLINE_SUITE)))

    tests = for "PLUMBLINE_TEST " <> json <- lines, do: JSON.decode!(json)
    minimum = spec.settings.minimum

    passed =
      for %{"status" => "pass", "file" => file, "id" => id, "scenario" => scenario} <- tests,
          is_binary(id) and id != "",
          is_binary(scenario) and scenario != "",
          is_map_key(minimum, file),
          do: {file, scenario}

    counts = Enum.frequencies(passed)

    missing =
      for {file, scenarios} <- minimum,
          {scenario, limit} <- scenarios,
          actual = Map.get(counts, {file, scenario}, 0),
          actual < limit,
          do: "#{file} #{scenario} expected at least #{limit}, got #{actual}"

    cond do
      length(lines) != length(tests) + 1 or List.last(lines) != "PLUMBLINE_SUITE #{length(tests)}" or
          length(Enum.uniq_by(tests, & &1["id"])) != length(tests) ->
        {:error, "Incomplete or duplicate provider replay results."}

      missing != [] ->
        {:error, Enum.join(Enum.sort(missing), "\n")}

      length(tests) != length(passed) ->
        {:error, "A replay failed, did not run, lacks a scenario tag or has an unexpected file."}

      true ->
        {:ok,
         %Observation{
           metrics: %{
             replays: length(passed),
             scenarios: map_size(counts),
             suites: map_size(minimum)
           }
         }}
    end
  end
end

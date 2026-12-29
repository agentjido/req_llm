defmodule ReqLLM.Checks.ProviderReplay do
  @moduledoc false
  @behaviour Plumbline.Plugin

  alias Plumbline.{Check, Plugin}
  alias Plumbline.Plugins.Mix.Test.Events
  alias ReqLLM.Compatibility.ScenarioCatalog

  @fact "provider_replay"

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

  @env [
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
    {"REQ_LLM_EXCLUDE", nil}
  ]

  @impl true
  @spec check() :: Check.t()
  def check, do: Check.new!(:required, @fact, min: replays(@minimum), requires: ["compile"])

  @impl true
  @spec observe([String.t()], keyword()) :: Plugin.reading()
  def observe(keys, _opts) do
    {output, code} = System.cmd("mix", args(), env: env(), stderr_to_stdout: true)
    Plugin.result(keys, decode(output, code, settings()))
  end

  @impl true
  @spec recommend(map()) :: {String.t(), [String.t()]}
  def recommend(_row) do
    {"Restore the recorded provider replays named in .plumbline.exs.",
     ["mix", "plumbline", "--only", @fact]}
  end

  @doc "Run the replay suites once, offline, with case and fixture evidence."
  @spec args() :: [String.t()]
  def args,
    do: ~w(test --seed 0 --include coverage) ++ Events.args() ++ Enum.sort(Map.keys(@minimum))

  @doc "Force offline replay and clear live, recording and model selection settings."
  @spec env() :: [{String.t(), String.t() | nil}]
  def env, do: @env

  @doc "The scenario minimums and the recordings the catalog lists for them."
  @spec settings() :: %{minimum: map(), fixtures: [String.t()]}
  def settings, do: %{minimum: @minimum, fixtures: required_fixtures()}

  defp required_fixtures(catalog \\ ScenarioCatalog) do
    Code.prepend_path(Mix.Project.compile_path())

    unless Code.ensure_loaded?(catalog) do
      Mix.raise("Run mix compile before checking provider replays.")
    end

    fixtures =
      for {"test/coverage/" <> suite, scenarios} <- @minimum,
          {scenario, _} <- scenarios,
          name <- catalog.fixtures(scenario) do
        Path.join(Path.dirname(suite), name)
      end

    Enum.sort(fixtures)
  end

  @doc "Count passing replays, or explain the first unmet requirement."
  @spec decode(String.t(), non_neg_integer(), map()) :: {:ok, map()} | {:error, String.t()}
  def decode(output, code, settings) do
    with {:ok, tests} <- Events.read(output),
         :ok <- exit_status(code) do
      reads =
        for [_, key] <- Regex.scan(~r/REQ_LLM_REPLAY (\S+)/, output), into: MapSet.new(), do: key

      check(tests, reads, settings)
    end
  end

  defp exit_status(0), do: :ok
  defp exit_status(code), do: {:error, "The replay run exited with status #{code}."}

  defp check(tests, reads, %{minimum: minimum, fixtures: fixtures}) do
    passed =
      for %{"outcome" => "passed", "file" => file, "tags" => %{"scenario" => scenario}} <- tests,
          get_in(minimum, [file, to_string(scenario)]),
          do: {file, to_string(scenario)}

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
        {:ok, %{@fact => length(passed)}}
    end
  end

  defp replays(minimum) do
    minimum |> Map.values() |> Enum.flat_map(&Map.values/1) |> Enum.sum()
  end
end

[
  {:jido, coverage: 91},
  ReqLLM.Checks.ProviderReplay,
  {:behavior, requirements: ["req_llm.routing.I1", "req_llm.stream.I1"]},
  {:test_suite,
   routing_cases: [
     file: "test/plumbline/behavior/routing_test.exs",
     scenarios: %{"inline" => 1, "isolation" => 1, "invalid" => 1}
   ],
   stream_cases: [
     file: "test/plumbline/behavior/stream_test.exs",
     scenarios: %{
       "interleaved" => 1,
       "opening_fragment" => 1,
       "mixed_output" => 1,
       "non_object" => 1,
       "truncated" => 1
     }
   ]}
]

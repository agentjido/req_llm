defmodule Mix.Tasks.ReqLlm.ModelCompat.ReportTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mix.Tasks.ReqLlm.ModelCompat.Report
  alias ReqLLM.Compatibility.Evidence

  @now ~U[2026-12-22 00:00:00Z]

  defp options(overrides) do
    Map.merge(
      %{sample_specs: nil, evidence: nil, operation: :text, tested: 0, excluded: 0},
      overrides
    )
  end

  describe "available/4" do
    test "lists every model with its saved status and marks providers without an implementation" do
      models = %{
        openai: [%{"id" => "a"}, %{"id" => "b"}, %{"id" => "c"}, %{"id" => "d"}],
        futurelabs: [%{"id" => "x"}]
      }

      statuses = %{"openai:a" => "pass", "openai:b" => "fail", "openai:c" => "excluded"}

      output =
        capture_io(fn ->
          Report.available(
            models,
            MapSet.new([:openai]),
            statuses,
            options(%{tested: 3, excluded: 1})
          )
        end)

      assert output =~ "OpenAI\e[0m\e[2m (1/4 passing)"
      assert output =~ "Futurelabs\e[0m\e[2m (no provider yet)"
      assert output =~ "\e[32m✓\e[0m a\n"
      assert output =~ "\e[31m✗\e[0m b\n"
      assert output =~ "\e[33m⊘\e[0m c\n"
      assert output =~ "\e[2m•\e[0m d\n"
      assert output =~ "1/2 providers implemented • 5 models • 3 tested • 1 passing • 1 excluded"
      refute output =~ "[support:"
    end

    test "a sample list hides other models and unknown catalog models are reported as unsupported" do
      models = %{openai: [%{"id" => "gpt-4o-mini"}, %{"id" => "not-in-catalog"}, %{"id" => "o3"}]}

      output =
        capture_io(fn ->
          Report.available(
            models,
            MapSet.new([:openai]),
            %{},
            options(%{
              sample_specs: ["openai:gpt-4o-mini", "openai:not-in-catalog"],
              evidence: Evidence.load!()
            })
          )
        end)

      assert output =~ "(0/2 passing)"
      assert output =~ ~r/not-in-catalog\e\[2m \[support: unsupported\]/
      assert output =~ ~r/gpt-4o-mini\e\[2m \[support: \w+\]/
      refute output =~ "o3"
    end
  end

  describe "status/3" do
    test "an empty registry reports zero coverage instead of dividing by zero" do
      output = capture_io(fn -> Report.status(%{}, MapSet.new(), %{}) end)

      assert output =~ "Overall Coverage: 0/0 models validated (0.0%)"
    end

    test "an unrecognized saved status is shown as unknown" do
      output =
        capture_io(fn ->
          Report.status(%{openai: [%{"id" => "a"}]}, MapSet.new([:openai]), %{
            "openai:a" => "stale"
          })
        end)

      assert output =~ "\e[2m?\e[0m a"
    end
  end

  describe "enhanced/5" do
    test "historical and retired models show lifecycle details without a run result" do
      models = [
        {:google, "gemini-2.5-pro"},
        {:anthropic, "claude-sonnet-4-5-20250929"},
        {:minimax, "MiniMax-M2"}
      ]

      output = capture_io(fn -> assert Report.enhanced(models, [], %{}, 0, @now) == :ok end)

      assert output =~ ~r/HISTORICAL \(1\):.*\n  \e\[2m○\e\[0m gemini-2\.5-pro/
      assert output =~ ~r/RETIRED \(1\):.*\n  \e\[2m❌\e\[0m claude-sonnet-4-5-20250929/
      assert output =~ "claude-sonnet-4-5-20250929 \e[2m(retired 2026-11-30)"
      assert output =~ "aliases: claude-sonnet-4-5, claude-sonnet-4.5"
      assert output =~ "replacement: claude-sonnet-5-5"
      assert output =~ "MiniMax-M2 \e[2m(retired)"
      refute output =~ "Overall Coverage"
    end

    test "a retired model run is marked by its outcome but kept out of active totals" do
      models = [{:anthropic, "claude-sonnet-4-5-20250929"}, {:minimax, "MiniMax-M2"}]

      results = [
        %{
          provider: :anthropic,
          model_id: "claude-sonnet-4-5-20250929",
          status: :fail,
          fixtures: [],
          error: "gone"
        },
        %{provider: :minimax, model_id: "MiniMax-M2", status: :pass, fixtures: [], error: nil}
      ]

      output =
        capture_io(fn -> assert Report.enhanced(models, results, %{}, 0, @now) == :error end)

      assert output =~ "\e[31m✗\e[0m claude-sonnet-4-5-20250929"
      assert output =~ "\e[32m✓\e[0m MiniMax-M2"
      refute output =~ "Summary:"
      refute output =~ "Overall Coverage"
    end
  end
end

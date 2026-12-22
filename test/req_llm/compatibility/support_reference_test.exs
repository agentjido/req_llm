defmodule ReqLLM.Compatibility.SupportReferenceTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Compatibility.SupportReference

  @checked_at "2026-07-01T00:00:00Z"

  @evidence %{
    "schema_version" => 1,
    "generated_at" => "2026-07-16T00:00:00Z",
    "models" => %{
      "openai:gpt-4o-mini" => %{
        "provider" => "openai",
        "model" => "gpt-4o-mini",
        "surfaces" => %{
          "openai.ocr" => %{
            "provider" => "openai",
            "operation" => "ocr",
            "scenarios" => %{
              "retired_ocr" => %{
                "proof" => "fixture_replay",
                "observations" => [
                  %{"status" => "pass", "checked_at" => @checked_at, "mode" => "replay"}
                ]
              }
            }
          },
          "openai.responses" => %{
            "provider" => "openai",
            "operation" => "text",
            "scenarios" => %{"basic" => %{"proof" => "fixture_replay", "observations" => []}}
          }
        }
      }
    }
  }

  test "rows/2 defaults to the evidence timestamp and sorts surfaces" do
    rows = SupportReference.rows(@evidence)

    assert Enum.map(rows, &{&1.surface, &1.status.tier, &1.status.reason}) == [
             {"openai.ocr", :experimental, :no_fixture_backed_baseline},
             {"openai.responses", :experimental, :missing_evidence}
           ]

    assert Enum.map(rows, & &1.observed_scenarios) == [1, 1]
    assert hd(rows).modalities == %{input: MapSet.new(), output: MapSet.new()}
  end

  test "render/2 explains missing baselines and unknown modalities" do
    markdown = SupportReference.render(@evidence)

    assert markdown =~ "- Snapshot evaluated at: `2026-07-16T00:00:00Z`"
    assert markdown =~ "| Experimental | 2 |"

    assert markdown =~
             "| `gpt-4o-mini` | `ocr` | `openai.ocr` | unknown → unknown | Experimental | 0/0 | #{@checked_at} | no fixture-replay baseline |"

    assert markdown =~
             "| `gpt-4o-mini` | `text` | `openai.responses` | text → text | Experimental | 0/5 | — | missing evidence |"
  end
end

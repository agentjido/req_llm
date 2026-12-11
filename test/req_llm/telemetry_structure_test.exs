defmodule ReqLLM.TelemetryStructureTest do
  use ExUnit.Case, async: true

  @allowed_emitters ["lib/req_llm/telemetry.ex"]

  test "no telemetry emit outside ReqLLM.Telemetry" do
    found =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.reject(
        &(&1 in @allowed_emitters or String.starts_with?(&1, "lib/req_llm/telemetry/"))
      )
      |> Enum.filter(fn path ->
        source = File.read!(path)

        String.contains?(source, ":telemetry.execute") or
          String.contains?(source, ":telemetry.span")
      end)

    assert found == []
  end
end

defmodule ReqLLM.Telemetry.ReasoningTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Telemetry.Reasoning

  @model %LLMDB.Model{
    provider: :openai,
    id: "gpt-5",
    capabilities: %{reasoning: %{enabled: true}}
  }

  test "the explicit contract takes precedence and all HTTP body representations agree" do
    opts = [telemetry_reasoning_contract: :openai_effort]
    assert Reasoning.contract_for(@model, opts, nil) == :openai_effort
    data = %{"reasoning" => %{"effort" => "high"}}
    encoded = Jason.encode!(data)

    for source <- [data, encoded, [encoded], Request.new(options: %{json: [encoded]})] do
      assert %{effective_effort: :high, effective_mode: :enabled} =
               Reasoning.effective_reasoning(@model, :chat, source, :openai_effort)
    end

    for contract <- [
          :openai_effort,
          :anthropic_thinking,
          :alibaba_thinking,
          :thinking_toggle,
          :zenmux_reasoning
        ],
        bad <- ["{", [:invalid]] do
      refute Reasoning.effective_reasoning(@model, :chat, bad, contract).effective?
    end
  end

  test "requested effort distinguishes an explicit disable from an unrecognized value" do
    for {value, expected} <- [
          {"none", :none},
          {" ", nil},
          {"missing-effort-value", nil},
          {5, nil},
          {" high ", :high}
        ] do
      request =
        Reasoning.requested_reasoning(@model, :chat, [reasoning_effort: value], :openai_effort)

      assert request.requested_effort == expected
      assert request.requested? == (expected == :high)
    end
  end
end

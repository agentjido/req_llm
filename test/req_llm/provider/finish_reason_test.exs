defmodule ReqLLM.Provider.FinishReasonTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Provider.FinishReason
  alias ReqLLM.Providers.Google.InteractionsAPI.Decoder, as: InteractionsDecoder

  describe ":google_interactions_status" do
    test "maps all known interaction statuses, nil, and unknown values" do
      expected = [
        {"completed", :stop},
        {"requires_action", :tool_calls},
        {"incomplete", :incomplete},
        {"requires_continuation", :incomplete},
        {"budget_exceeded", :length},
        {"cancelled", :cancelled},
        {"failed", :error},
        {"in_progress", nil},
        {"queued", nil},
        {nil, nil},
        {"unexpected_status", :unknown},
        {:other, :unknown}
      ]

      for {status, reason} <- expected do
        assert FinishReason.normalize(:google_interactions_status, status) == reason
      end
    end

    test "Google Interactions decoder delegates status mapping while preserving tool call override" do
      fc_step = %{"type" => "function_call", "id" => "call_1", "name" => "lookup"}

      assert InteractionsDecoder.resolve_finish_reason("completed", [fc_step]) == :tool_calls

      assert InteractionsDecoder.resolve_finish_reason(
               "completed",
               [fc_step],
               MapSet.new(["call_1"])
             ) == :stop

      assert InteractionsDecoder.resolve_finish_reason("requires_action", []) == :tool_calls
      assert InteractionsDecoder.resolve_finish_reason("budget_exceeded", []) == :length
      assert InteractionsDecoder.resolve_finish_reason("in_progress", []) == nil
      assert InteractionsDecoder.resolve_finish_reason("queued", []) == nil
      assert InteractionsDecoder.resolve_finish_reason(nil, []) == nil
      assert InteractionsDecoder.resolve_finish_reason("novel", []) == :unknown
    end
  end

  describe ":openai_realtime_incomplete" do
    test "maps known incomplete reasons and defaults others to :incomplete" do
      assert FinishReason.normalize(:openai_realtime_incomplete, "max_output_tokens") == :length

      assert FinishReason.normalize(:openai_realtime_incomplete, "content_filter") ==
               :content_filter

      assert FinishReason.normalize(:openai_realtime_incomplete, "turn_detected") == :incomplete
      assert FinishReason.normalize(:openai_realtime_incomplete, nil) == :incomplete
      assert FinishReason.normalize(:openai_realtime_incomplete, :other) == :incomplete
    end
  end

  describe ":openai_responses_background" do
    test "maps background status tuples and standalone statuses" do
      assert FinishReason.normalize(:openai_responses_background, {"queued", :stop}) == nil
      assert FinishReason.normalize(:openai_responses_background, {"in_progress", :stop}) == nil
      assert FinishReason.normalize(:openai_responses_background, {"failed", :stop}) == :error

      assert FinishReason.normalize(:openai_responses_background, {"cancelled", :stop}) ==
               :cancelled

      assert FinishReason.normalize(:openai_responses_background, {"completed", :tool_calls}) ==
               :tool_calls

      assert FinishReason.normalize(:openai_responses_background, {"incomplete", :length}) ==
               :length

      assert FinishReason.normalize(:openai_responses_background, {"other", :stop}) == :unknown

      assert FinishReason.normalize(:openai_responses_background, "queued") == nil
      assert FinishReason.normalize(:openai_responses_background, "in_progress") == nil
      assert FinishReason.normalize(:openai_responses_background, "failed") == :error
      assert FinishReason.normalize(:openai_responses_background, "cancelled") == :cancelled
      assert FinishReason.normalize(:openai_responses_background, "other") == :unknown
    end
  end
end

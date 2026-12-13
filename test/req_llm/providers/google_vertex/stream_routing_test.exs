defmodule ReqLLM.Providers.GoogleVertex.StreamRoutingTest do
  use ExUnit.Case, async: true
  alias ReqLLM.Providers.GoogleVertex

  test "hosted Gemini and Claude use their own reasoning and stream formats" do
    gemini = %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "ok"}]}}]}

    claude = %{
      "type" => "content_block_delta",
      "index" => 0,
      "delta" => %{"type" => "text_delta", "text" => "ok"}
    }

    for {family, model_id, payload, contract} <- [
          {"gemini", "gemini-2.5-flash", gemini, :google_budget},
          {"claude", "claude-sonnet-4-5@20250929", claude, :platform_anthropic}
        ] do
      assert GoogleVertex.resolved_request_reasoning_contract(family, %{}) == contract
      model = %LLMDB.Model{provider: :google_vertex, id: model_id}
      event = %{data: payload}
      initial = GoogleVertex.init_stream_state(model)
      {chunks, state} = GoogleVertex.decode_stream_event(event, model, initial)
      assert Enum.any?(chunks, &(&1.text == "ok"))
      assert Enum.any?(GoogleVertex.decode_stream_event(event, model), &(&1.text == "ok"))
      assert {[], _} = GoogleVertex.flush_stream_state(model, state)
    end
  end

  test "the credential classifier distinguishes missing configuration from runtime errors" do
    assert GoogleVertex.credential_missing?(
             ArgumentError.exception("Google Cloud credentials required")
           )

    refute GoogleVertex.credential_missing?(
             RuntimeError.exception("Google Cloud credentials required")
           )

    refute GoogleVertex.credential_missing?(ArgumentError.exception("invalid region"))
  end
end

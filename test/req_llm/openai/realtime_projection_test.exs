defmodule ReqLLM.OpenAI.Realtime.ProjectionTest do
  use ExUnit.Case, async: true

  alias ReqLLM.OpenAI.Realtime
  alias ReqLLM.StreamEvent

  describe "project_event/2 response.done" do
    test "reports a failure without provider details as a generic realtime error" do
      event = done(%{"status" => "failed", "status_details" => %{"reason" => "unknown"}})

      assert [%StreamEvent{type: :error, data: %{type: "realtime_response_failed"}}] =
               Realtime.project_event(event).stream_events
    end

    test "treats unrecognised incomplete reasons as incomplete" do
      event =
        done(%{"status" => "incomplete", "status_details" => %{"reason" => "turn_detected"}})

      assert [%StreamEvent{type: :finish, data: %{finish_reason: :incomplete}, metadata: meta}] =
               Realtime.project_event(event).stream_events

      assert meta.status == "incomplete"
      assert meta.status_reason == "turn_detected"
    end

    test "emits nothing for a response that has not reached a terminal status" do
      assert Realtime.project_event(done(%{"status" => "in_progress"})).stream_events == []
    end

    test "finishes with stop when the output carries no function call" do
      for output <- ["not-a-list", ["text item", %{"type" => "message"}]] do
        event = done(%{"status" => "completed", "output" => output})

        assert [%StreamEvent{type: :finish, data: %{finish_reason: :stop}}] =
                 Realtime.project_event(event).stream_events
      end
    end

    test "copies cached input tokens only when the provider reports them" do
      cached =
        done(%{
          "status" => "completed",
          "usage" => %{
            "input_tokens" => 10,
            "output_tokens" => 4,
            "input_token_details" => %{"cached_tokens" => 6}
          }
        })

      uncached =
        done(%{"status" => "completed", "usage" => %{"input_tokens" => 10, "output_tokens" => 4}})

      assert [%StreamEvent{type: :usage, data: with_cache}, _finish] =
               Realtime.project_event(cached).stream_events

      assert [%StreamEvent{type: :usage, data: without_cache}, _finish] =
               Realtime.project_event(uncached).stream_events

      assert with_cache.input_tokens == 10
      assert with_cache.cached_tokens == 6
      assert without_cache.input_tokens == 10
      assert without_cache.output_tokens == 4
      assert Map.get(without_cache, :cached_tokens, 0) == 0
    end
  end

  describe "project_event/2 deltas and tool calls" do
    test "ignores a text delta without text" do
      event = %{"type" => "response.output_text.delta", "item_id" => "msg_1", "delta" => nil}
      assert Realtime.project_event(event).stream_events == []
    end

    test "uses index 0 for a tool call whose output index is invalid" do
      event = %{
        "type" => "response.output_item.added",
        "output_index" => -1,
        "item" => %{"type" => "function_call", "call_id" => "call_1", "name" => "lookup"}
      }

      assert [%StreamEvent{type: :tool_call_start, data: %{index: 0, id: "call_1"}}] =
               Realtime.project_event(event).stream_events
    end
  end

  describe "project_event/2 native redaction" do
    test "redacts sensitive atom keys and keeps nested lists of safe values" do
      event = %{
        "type" => "session.updated",
        "session" => %{token: "sk-private", modalities: ["text", "audio"]},
        "matrix" => [[1, 2], [3]]
      }

      native = Realtime.project_event(event).native

      assert native["session"] == %{token: "[REDACTED]", modalities: ["text", "audio"]}
      assert native["matrix"] == [[1, 2], [3]]
    end

    test "accepts keys that are neither atoms nor strings" do
      event = %{"type" => "session.updated", "session" => %{1 => "one"}}
      assert Realtime.project_event(event).native["session"] == %{1 => "one"}
    end
  end

  defp done(response) do
    %{
      "type" => "response.done",
      "event_id" => "evt_done",
      "response" => Map.put(response, "id", "resp_1")
    }
  end
end

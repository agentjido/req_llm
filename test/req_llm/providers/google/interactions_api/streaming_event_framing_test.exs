defmodule ReqLLM.Providers.Google.InteractionsAPI.StreamingEventFramingTest do
  @moduledoc """
  Interactions API SSE event classification, framing edge cases and stateless decoding.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.StreamChunk

  setup do
    {:ok, model} = ReqLLM.model("google:gemini-4-hydrogen")
    %{model: model}
  end

  describe "stream_event?/1" do
    test "recognizes an Interactions payload without an SSE event name" do
      assert InteractionsAPI.stream_event?(%{data: %{"event_type" => "step.delta"}})
    end

    test "rejects malformed JSON that only mentions event_type and non-map events" do
      refute InteractionsAPI.stream_event?(%{data: ~s({"event_type": "step.delta)})
      refute InteractionsAPI.stream_event?("event_type")
    end
  end

  describe "decode_stream_event/3" do
    test "starts from a fresh state when none is given", %{model: model} do
      event = %{
        event: "step.delta",
        data: %{
          "event_type" => "step.delta",
          "index" => 0,
          "delta" => %{"type" => "text", "text" => "Hi"}
        }
      }

      assert {[%StreamChunk{type: :content, text: "Hi"}], %{__api__: :interactions}} =
               InteractionsAPI.decode_stream_event(event, model, nil)
    end

    test "done markers and undecodable payloads leave the state unchanged", %{model: model} do
      state = InteractionsAPI.init_stream_state(model)

      assert {[], ^state} = InteractionsAPI.decode_stream_event(%{event: "done"}, model, state)

      assert {[], ^state} =
               InteractionsAPI.decode_stream_event(%{"event" => "done"}, model, state)

      assert {[], ^state} =
               InteractionsAPI.decode_stream_event(%{event: "x", data: 42}, model, state)
    end

    test "a failed status update carries the first error message", %{model: model} do
      event = %{
        event: "interaction.status_update",
        data: %{
          "event_type" => "interaction.status_update",
          "interaction_id" => "int_1",
          "status" => "failed",
          "errors" => [%{"message" => "Quota exhausted"}]
        }
      }

      {[%StreamChunk{type: :meta, metadata: meta}], _state} =
        InteractionsAPI.decode_stream_event(
          event,
          model,
          InteractionsAPI.init_stream_state(model)
        )

      assert %ResponseError{reason: "Quota exhausted"} = meta.error
    end

    test "flushing a missing state returns a fresh Interactions state", %{model: model} do
      assert {[], %{__api__: :interactions}} = InteractionsAPI.flush_stream_state(model, nil)
    end
  end

  describe "decode_stateless_stream_event/2" do
    test "a built-in tool step.stop emits the step and its usage", %{model: model} do
      step = %{"type" => "url_context_call", "id" => "u1", "arguments" => %{"urls" => ["a"]}}

      chunks =
        InteractionsAPI.decode_stateless_stream_event(
          %{
            event: "step.stop",
            data: %{
              "event_type" => "step.stop",
              "index" => 0,
              "step" => step,
              "usage" => %{"total_input_tokens" => 5, "total_output_tokens" => 1}
            }
          },
          model
        )

      assert [%StreamChunk{type: :content_part} = block, %StreamChunk{type: :meta} = meta] =
               chunks

      assert block.content_part.data == step
      assert meta.metadata.provider_meta["builtin_tools"] == [step]
      assert meta.metadata.usage.input_tokens == 5
    end

    test "other events decode as if from a fresh stream", %{model: model} do
      assert [%StreamChunk{type: :content, text: "Hi"}] =
               InteractionsAPI.decode_stateless_stream_event(
                 %{
                   "event_type" => "step.delta",
                   "index" => 0,
                   "delta" => %{"type" => "text", "text" => "Hi"}
                 },
                 model
               )
    end

    test "non-map events decode to nothing", %{model: model} do
      assert InteractionsAPI.decode_stateless_stream_event("garbage", model) == []
    end
  end
end

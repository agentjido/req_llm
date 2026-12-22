defmodule ReqLLM.OpenTelemetry.SharedTest do
  use ExUnit.Case, async: true

  alias ReqLLM.OpenTelemetry.Shared

  describe "content_mode/1" do
    test "resolves the supported modes and aliases" do
      assert Shared.content_mode([]) == :none
      assert Shared.content_mode(content: :attributes) == :attributes
      assert Shared.content_mode(content: true) == :attributes
      assert Shared.content_mode(content: :event) == :event
      assert Shared.content_mode(content: :none) == :none
    end

    test "treats false and unrecognized values as :none" do
      assert Shared.content_mode(content: false) == :none
      assert Shared.content_mode(content: :everything) == :none
      assert Shared.content_mode(content: "attributes") == :none
    end
  end

  describe "merge_langfuse/3" do
    test "adds the completion start time from the first streamed chunk" do
      started = System.convert_time_unit(1_700_000_000_000_000, :microsecond, :native)
      ttfc = System.convert_time_unit(250_000, :microsecond, :native)

      metadata = %{
        request_started_system_time: started,
        streaming: %{first_chunk_at: 123, time_to_first_chunk: ttfc}
      }

      assert Shared.merge_langfuse(%{"a" => 1}, metadata, langfuse: true) == %{
               "a" => 1,
               "langfuse.observation.completion_start_time" => "2023-11-14T22:13:20.250000Z"
             }
    end

    test "skips the completion start time when the stream has no first chunk or start time" do
      ttfc = System.convert_time_unit(1, :millisecond, :native)

      for metadata <- [
            %{request_started_system_time: 1, streaming: %{first_chunk_at: nil}},
            %{streaming: %{first_chunk_at: 1, time_to_first_chunk: ttfc}},
            %{request_started_system_time: 1}
          ] do
        assert Shared.merge_langfuse(%{}, metadata, langfuse: true) == %{}
      end
    end

    test "adds a JSON cost breakdown only when langfuse is enabled" do
      metadata = %{usage: %{input_cost: 0.5, total_cost: 0.5}}

      assert %{"langfuse.observation.cost_details" => json} =
               Shared.merge_langfuse(%{}, metadata, langfuse: true)

      assert Jason.decode!(json) == %{"input" => 0.5, "total" => 0.5}
      assert Shared.merge_langfuse(%{}, metadata, []) == %{}
    end
  end

  describe "error_message/1" do
    test "renders exceptions, strings, atoms and other terms" do
      assert Shared.error_message(nil) == nil
      assert Shared.error_message(RuntimeError.exception("boom")) == "boom"
      assert Shared.error_message("plain") == "plain"
      assert Shared.error_message(:timeout) == "timeout"
      assert Shared.error_message({:closed, 1}) == "{:closed, 1}"
    end
  end
end

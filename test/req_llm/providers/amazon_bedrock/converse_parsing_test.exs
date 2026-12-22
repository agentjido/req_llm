defmodule ReqLLM.Providers.AmazonBedrock.ConverseParsingTest do
  @moduledoc """
  Tests Converse response parsing and stream chunk decoding for roles, tool
  call deduplication, malformed tool JSON, reasoning and unknown events.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.AmazonBedrock.Converse
  alias ReqLLM.StreamChunk

  describe "parse_response/2" do
    test "returns no message when the output has none" do
      assert {:ok, response} = Converse.parse_response(%{"stopReason" => "end_turn"}, [])

      assert response.message == nil
      assert response.finish_reason == :stop
    end

    test "accepts message text as a string or a list of text blocks" do
      for content <- ["Hi", [%{"text" => "Hi"}]] do
        assert {:ok, response} = Converse.parse_response(body("assistant", content), [])
        assert ReqLLM.Response.text(response) == "Hi"
        assert response.message.reasoning_details == nil
        assert response.finish_reason == :stop
      end
    end

    test "keeps the role Bedrock reports" do
      for {role, expected} <- [
            {"user", :user},
            {"system", :system},
            {"tool", :tool},
            {"unexpected", :assistant}
          ] do
        assert {:ok, response} = Converse.parse_response(body(role, [%{"text" => "Hi"}]), [])
        assert response.message.role == expected
      end
    end

    test "drops images and unknown blocks from the message content" do
      content = [
        %{"image" => %{"format" => "png", "source" => %{"bytes" => "AAAA"}}},
        %{"video" => %{}},
        %{"text" => "Caption"}
      ]

      assert {:ok, response} = Converse.parse_response(body("assistant", content), [])
      assert response.message.content == [ContentPart.text("Caption")]
    end

    test "removes duplicate tool calls with the same name and input" do
      tool_use = fn id ->
        %{"toolUse" => %{"toolUseId" => id, "name" => "add", "input" => %{"a" => 1}}}
      end

      content = [
        tool_use.("call_1"),
        tool_use.("call_2"),
        %{"toolUse" => %{"toolUseId" => "call_3", "name" => "add", "input" => %{"a" => 2}}}
      ]

      log =
        capture_log(fn ->
          assert {:ok, response} = Converse.parse_response(body("assistant", content), [])

          assert Enum.map(response.message.tool_calls, & &1.id) == ["call_1", "call_3"]
        end)

      assert log =~ "Removed 1 duplicate tool call(s)"
    end

    test "strips the null tool JSON some models answer with" do
      content = [%{"text" => ~s({"name": null, "parameters": null})}, %{"text" => "Real answer"}]

      log =
        capture_log(fn ->
          assert {:ok, response} = Converse.parse_response(body("assistant", content), [])
          assert response.message.content == [ContentPart.text("Real answer")]
        end)

      assert log =~ "Stripped malformed tool JSON"
    end

    test "keeps tool JSON text without nulls" do
      text = ~s({"name": "add", "parameters": {"a": 1}})

      assert {:ok, response} = Converse.parse_response(body("assistant", [%{"text" => text}]), [])
      assert response.message.content == [ContentPart.text(text)]
    end
  end

  describe "parse_stream_chunk/2" do
    test "emits reasoning text and skips empty or signature-only reasoning" do
      chunk = fn reasoning -> delta(%{"reasoningContent" => reasoning}) end

      assert {:ok, %StreamChunk{type: :thinking, text: "Hmm"}} =
               Converse.parse_stream_chunk(chunk.(%{"text" => "Hmm"}), "m")

      assert {:ok, nil} = Converse.parse_stream_chunk(chunk.(%{"text" => ""}), "m")
      assert {:ok, nil} = Converse.parse_stream_chunk(chunk.(%{"signature" => "sig"}), "m")
    end

    test "ignores deltas it does not know and rejects unknown events" do
      assert {:ok, nil} = Converse.parse_stream_chunk(delta(%{"image" => %{}}), "m")
      assert {:error, :unknown_chunk_type} = Converse.parse_stream_chunk(%{"ping" => %{}}, "m")
    end
  end

  describe "decode_stream_event/2 and flush_stream_state/1" do
    test "drops unknown events and keeps the state" do
      state = Converse.init_stream_state()
      assert Converse.decode_stream_event(%{"ping" => %{}}, state) == {[], state}
    end

    test "flushing without state returns a fresh state" do
      assert Converse.flush_stream_state(nil) == {[], Converse.init_stream_state()}
    end

    test "joins redacted fragments that are not base64 as text" do
      events = [
        delta(%{"reasoningContent" => %{"redactedContent" => "not base64!"}}),
        delta(%{"reasoningContent" => %{"redactedContent" => "?more"}}),
        %{"contentBlockStop" => %{"contentBlockIndex" => 0}}
      ]

      {chunks, _state} =
        Enum.reduce(events, {[], nil}, fn event, {acc, state} ->
          {chunks, state} = Converse.decode_stream_event(event, state)
          {acc ++ chunks, state}
        end)

      assert [%StreamChunk{metadata: %{reasoning_details: [detail]}}] = chunks
      assert detail.encrypted? == true
      assert detail.provider_data == %{"redactedContent" => "not base64!?more"}
    end
  end

  defp body(role, content) do
    %{
      "output" => %{"message" => %{"role" => role, "content" => content}},
      "stopReason" => "end_turn"
    }
  end

  defp delta(delta), do: %{"contentBlockDelta" => %{"contentBlockIndex" => 0, "delta" => delta}}
end

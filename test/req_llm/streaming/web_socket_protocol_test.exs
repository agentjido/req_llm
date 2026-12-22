defmodule ReqLLM.Streaming.WebSocketProtocolTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Streaming.WebSocketProtocol

  test "parses json websocket message into stream event" do
    message = Jason.encode!(%{"type" => "response.output_text.delta", "delta" => "Hello"})

    assert {:ok, [%{event: "response.output_text.delta", data: %{"delta" => "Hello"}}], ""} =
             WebSocketProtocol.parse_message(message, "")
  end

  test "identifies terminal response messages" do
    message = Jason.encode!(%{"type" => "response.completed"})

    assert WebSocketProtocol.terminal_message?(message)
  end

  test "identifies error messages" do
    message = Jason.encode!(%{"type" => "error", "error" => %{"message" => "boom"}})

    assert WebSocketProtocol.error_message?(message)
  end

  test "buffers a message split across frames until it decodes" do
    message = Jason.encode!(%{"event" => "response.created", "id" => "resp_1"})
    {head, tail} = String.split_at(message, 10)

    assert {:incomplete, ^head} = WebSocketProtocol.parse_message(head, nil)

    assert {:ok, [%{event: "response.created", data: %{"id" => "resp_1"}}], ""} =
             WebSocketProtocol.parse_message(tail, head)
  end

  test "returns non-object JSON without an event type" do
    assert {:ok, [%{data: [1, 2]} = event], ""} = WebSocketProtocol.parse_message("[1,2]")
    refute Map.has_key?(event, :event)
  end

  test "rejects malformed JSON and keeps the buffer for non-binary chunks" do
    assert {:error, %Jason.DecodeError{}} = WebSocketProtocol.parse_message("{]x}", "")
    assert {:incomplete, "partial"} = WebSocketProtocol.parse_message(nil, "partial")
  end

  test "recognizes terminal messages by type or event and nothing else" do
    assert WebSocketProtocol.terminal_message?(~s({"event":"response.incomplete"}))
    refute WebSocketProtocol.terminal_message?(~s({"type":"response.output_text.delta"}))
    refute WebSocketProtocol.terminal_message?(~s({"id":"resp_1"}))
    refute WebSocketProtocol.terminal_message?("not json")
  end

  test "recognizes error messages by type, event or error field" do
    assert WebSocketProtocol.error_message?(~s({"event":"error"}))
    assert WebSocketProtocol.error_message?(~s({"error":{"code":"rate_limited"}}))
    refute WebSocketProtocol.error_message?(~s({"type":"response.completed"}))
    refute WebSocketProtocol.error_message?("[]")
  end

  test "decodes raw messages" do
    assert {:ok, %{"type" => "ping"}} = WebSocketProtocol.decode_message(~s({"type":"ping"}))
    assert {:error, %Jason.DecodeError{}} = WebSocketProtocol.decode_message("{")
  end
end

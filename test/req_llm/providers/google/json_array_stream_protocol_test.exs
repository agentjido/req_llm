defmodule ReqLLM.Providers.Google.JsonArrayStreamProtocolTest do
  @moduledoc """
  Google `streamGenerateContent` JSON array framing through `parse_stream_protocol/2`.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Google

  test "a whitespace buffer before the opening bracket still selects JSON array framing" do
    assert {:ok, [%{data: %{"a" => 1}}], nil} =
             Google.parse_stream_protocol(~s([{"a":1}]), "\n")
  end

  test "a bare buffer state continues an array that already started" do
    assert {:ok, [%{data: %{"b" => 2}}], nil} =
             Google.parse_stream_protocol(~s({"b":2}]), {:json_array, ""})
  end

  test "an element split across chunks is held until it is complete" do
    assert {:incomplete, state} = Google.parse_stream_protocol(~s([{"text":"par), nil)

    assert {:ok, [%{data: %{"text" => "partial"}}], nil} =
             Google.parse_stream_protocol(~s(tial"}]), state)
  end

  test "rejects content after the closing bracket" do
    assert {:error, :invalid_json_array_stream} =
             Google.parse_stream_protocol(~s([{"a":1}] trailing), nil)
  end

  test "rejects array elements that are not JSON objects or arrays" do
    assert {:error, :invalid_json_array_stream} = Google.parse_stream_protocol("[42]", nil)
    assert {:error, :invalid_json_array_stream} = Google.parse_stream_protocol("[[1]]", nil)
  end
end

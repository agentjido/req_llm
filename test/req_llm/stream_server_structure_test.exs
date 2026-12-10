defmodule ReqLLM.StreamServerStructureTest do
  use ExUnit.Case, async: true

  @path "lib/req_llm/stream_server.ex"

  @forbidden [
    {":telemetry.execute", "telemetry emission belongs to ReqLLM.Telemetry"},
    {"ReqLLM.Telemetry.stop_stream", "stream stop goes through ReqLLM.Telemetry.StreamHooks"},
    {"ReqLLM.Telemetry.exception_stream",
     "stream exception goes through ReqLLM.Telemetry.StreamHooks"},
    {"ReqLLM.Telemetry.retry_request", "retry events go through ReqLLM.Telemetry.StreamHooks"},
    {"File.write", "fixture files are written by ReqLLM.FixtureCapture"},
    {"save_streaming_fixture", "fixture save goes through ReqLLM.FixtureCapture"},
    {"Pipeline.", "usage and pricing go through ReqLLM.Usage.StreamMerge"},
    {"pricing_context(", "usage and pricing go through ReqLLM.Usage.StreamMerge"},
    {"resolved_pricing_fact_keys", "pricing facts go through ReqLLM.Usage.StreamMerge"},
    {"Decoder.decode(", "decoding goes through ReqLLM.StreamServer.Decode"},
    {"Jason.decode", "object JSON goes through ReqLLM.StreamServer.ObjectJSON"},
    {"ChunkAccumulator.", "message accumulation goes through ReqLLM.StreamServer.Message"},
    {"finish_reason: \"", "finish reason strings go through ReqLLM.Provider.FinishReason"},
    {"require Logger", "StreamServer logs nothing itself"}
  ]

  test "stream_server.ex holds no decode, usage, fixture, or telemetry work" do
    source = File.read!(@path)

    found =
      for {needle, reason} <- @forbidden,
          String.contains?(source, needle),
          do: "#{needle}: #{reason}"

    assert found == []
  end
end

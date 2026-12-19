defmodule ReqLLM.Coverage.Minimax.VideoGenerationTest do
  use ReqLLM.ProviderTest.Video,
    provider: :minimax,
    models: ["MiniMax-H3", "MiniMax-H3-Highspeed", "MiniMax-H3-Lite"]
end

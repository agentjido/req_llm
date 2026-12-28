defmodule ReqLLM.Coverage.TrustedRouter.VideoGenerationTest do
  use ReqLLM.ProviderTest.Video,
    provider: :trustedrouter,
    request: [duration: 4, resolution: "480p", provider_options: [generate_audio: false]]
end

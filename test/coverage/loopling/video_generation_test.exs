defmodule ReqLLM.Coverage.Loopling.VideoGenerationTest do
  @moduledoc """
  loopling image to video: upload of the first frame, submission and every poll.

  To record it again, set `LOOPLING_API_KEY`, `REQ_LLM_FIXTURES_MODE=record`,
  `REQ_LLM_FIXTURE_RECORD_ROOT` and `REQ_LLM_MODELS=loopling:happywan`.
  """

  use ReqLLM.ProviderTest.Video,
    provider: :loopling,
    content: [
      prompt: "The camera slowly moves closer",
      first_frame_image: {:file, "priv/examples/test.jpg"}
    ],
    request: [duration: 2, resolution: "480p"],
    timeout: 1_800_000
end

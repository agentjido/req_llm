defmodule ReqLLM.SpeechPlanningTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  test "speak returns the model resolution error for an unknown model" do
    assert {:error, error} = ReqLLM.model("unsupported:tts-1")
    assert {:error, ^error} = ReqLLM.Speech.speak("unsupported:tts-1", "Hello")
    assert {:error, ^error} = ReqLLM.Speech.speak_detailed("unsupported:tts-1", "Hello")
  end
end

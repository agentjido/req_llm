defmodule ReqLLM.TranscriptionPlanningTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  test "transcribe returns the model resolution error for an unknown model" do
    audio = {:binary, "data", "audio/mpeg"}

    assert {:error, error} = ReqLLM.model("unsupported:whisper-1")
    assert {:error, ^error} = ReqLLM.Transcription.transcribe("unsupported:whisper-1", audio)

    assert {:error, ^error} =
             ReqLLM.Transcription.transcribe_detailed("unsupported:whisper-1", audio)
  end
end

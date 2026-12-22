defmodule ReqLLM.Providers.StepFunAudioFormatsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.StepFunAI

  defp model(id), do: ReqLLM.model!(%{id: id, provider: :stepfun_ai})

  test "maps audio media types to StepFun ASR input formats" do
    for {media_type, format} <- [
          {"audio/mpeg", "mp3"},
          {"audio/mp3", "mp3"},
          {"audio/wav", "wav"},
          {"audio/x-wav", "wav"},
          {"audio/ogg", "ogg"},
          {"audio/opus", "ogg"},
          {"audio/mp4", "m4a"},
          {"audio/m4a", "m4a"}
        ] do
      assert {:ok, request} =
               StepFunAI.prepare_request(
                 :transcription,
                 model("stepaudio-3-asr-max"),
                 "audio",
                 api_key: "test-key",
                 media_type: media_type
               )

      assert request.options[:json].audio.input.format == %{type: format},
             "unexpected format for #{media_type}"
    end
  end

  test "defaults to mp3 when no media type is given" do
    assert {:ok, request} =
             StepFunAI.prepare_request(:transcription, model("stepaudio-2.5-asr"), "audio",
               api_key: "test-key"
             )

    assert request.options[:json].audio.input.format == %{type: "mp3"}
  end

  test "rejects PCM without rate, bits and channel" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             StepFunAI.prepare_request(:transcription, model("stepaudio-3-asr-max"), "audio",
               api_key: "test-key",
               provider_options: [audio_format: %{type: "pcm", rate: 16_000}]
             )

    assert parameter == "StepFun PCM input requires audio_format rate, bits, and channel"
  end

  test "omits reasoning_effort :default from chat bodies" do
    {:ok, request} =
      StepFunAI.prepare_request(:chat, model("step-3.5-flash"), "Hello",
        api_key: "test-key",
        reasoning_effort: :default
      )

    body = request |> StepFunAI.encode_body() |> ReqLLM.Test.Helpers.json_body()

    refute Map.has_key?(body, "reasoning_effort")
    assert body["model"] == "step-3.5-flash"
  end
end

defmodule ReqLLM.Model.CapabilitiesTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.Model.Capabilities

  describe "supported?/2" do
    test "selects current StepFun speech and transcription models only" do
      for provider <- [:stepfun, :stepfun_ai] do
        assert Capabilities.supported?(model("stepaudio-3-tts", provider: provider), :speech)

        assert Capabilities.supported?(
                 model("stepaudio-3-asr-max", provider: provider),
                 :transcription
               )

        refute Capabilities.supported?(
                 model("stepaudio-2.5-asr-stream", provider: provider),
                 :transcription
               )

        refute Capabilities.supported?(
                 model("stepaudio-3-gen-preview",
                   provider: provider,
                   modalities: %{input: [:text], output: [:audio]}
                 ),
                 :speech
               )

        refute Capabilities.supported?(model("step-tts-2", provider: provider), :speech)
      end
    end

    test "classifies image models by output modality" do
      model =
        model("gpt-image-1.5", provider: :openai, modalities: %{input: [:text], output: [:image]})

      assert Capabilities.supported?(model, :image)
      refute Capabilities.supported?(model, :text)
    end

    test "classifies speech models by audio output" do
      model =
        model("eleven_multilingual_v2",
          provider: :elevenlabs,
          modalities: %{input: [:text], output: [:audio]}
        )

      assert Capabilities.supported?(model, :speech)
      refute Capabilities.supported?(model, :text)
    end

    test "classifies transcription models by audio input" do
      model =
        model("whisper-large-v3",
          provider: :groq,
          modalities: %{input: [:audio], output: [:text]}
        )

      assert Capabilities.supported?(model, :transcription)
      refute Capabilities.supported?(model, :text)
    end

    test "classifies OpenRouter transcription models by audio input" do
      model =
        model("openai/gpt-4o-mini-transcribe",
          provider: :openrouter,
          modalities: %{input: [:audio], output: [:text]}
        )

      assert Capabilities.supported?(model, :transcription)
      refute Capabilities.supported?(model, :text)
    end

    test "classifies rerank models by capability" do
      model = model("rerank-v3.5", provider: :cohere, capabilities: %{rerank: true})

      assert Capabilities.supported?(model, :rerank)
      refute Capabilities.supported?(model, :text)
    end

    test "classifies embeddings without treating ordinary chat as embedding" do
      embedding = model("text-embedding-3-small", capabilities: %{embeddings: %{enabled: true}})
      disabled = model("gpt-4o-mini", capabilities: %{chat: true, embeddings: %{enabled: false}})
      chat = model("gpt-4o-mini", capabilities: %{chat: true, embeddings: false})

      assert Capabilities.supported?(embedding, :embedding)
      refute Capabilities.supported?(disabled, :embedding)
      assert Capabilities.supported?(disabled, :text)
      refute Capabilities.supported?(chat, :embedding)
      assert Capabilities.supported?(chat, :text)
    end

    test "keeps multimodal chat models in text coverage" do
      model =
        model("gemini-2.0-flash",
          capabilities: %{chat: true},
          modalities: %{input: [:text, :image, :audio], output: [:text]}
        )

      assert Capabilities.supported?(model, :text)
      refute Capabilities.supported?(model, :transcription)
    end

    test "keeps image-generation models out of text coverage" do
      model =
        model("gemini-2.5-flash-image",
          provider: :google,
          capabilities: %{chat: true},
          modalities: %{input: [:text, :image], output: [:text, :image]}
        )

      assert Capabilities.supported?(model, :image)
      refute Capabilities.supported?(model, :text)
    end

    test "keeps unsupported specialty provider models out of text coverage" do
      transcription =
        model("qwen3-asr-flash",
          provider: :alibaba,
          modalities: %{input: [:audio], output: [:text]}
        )

      speech =
        model("canopylabs/orpheus-v1-english",
          provider: :groq,
          modalities: %{input: [:text], output: [:audio]}
        )

      refute Capabilities.supported?(transcription, :text)
      refute Capabilities.supported?(transcription, :transcription)
      assert Capabilities.type(transcription) == "transcription"

      refute Capabilities.supported?(speech, :text)
      refute Capabilities.supported?(speech, :speech)
      assert Capabilities.type(speech) == "speech"
    end
  end

  test "type uses declared capabilities before model name hints and ignores disabled flags" do
    for {caps, expected} <- [
          {%{embeddings: true, images: true}, "embedding"},
          {%{images: %{enabled: true}}, "image"},
          {%{rerank: %{"enabled" => true}}, "rerank"},
          {%{ocr: true}, "ocr"},
          {%{video: true}, "video"},
          {%{embeddings: %{"enabled" => false}}, "text"}
        ] do
      assert Capabilities.type(%{id: "example", capabilities: caps}) == expected
    end

    for flag <- [%{enabled: false}, %{"enabled" => false}] do
      model = %LLMDB.Model{
        provider: :openai,
        id: "text-embedding-3-small",
        capabilities: %{embeddings: flag}
      }

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Capabilities.validate_model(model, :embedding)
    end

    refute Capabilities.supported?(%{}, :unknown)
  end

  defp model(id, attrs) do
    attrs
    |> Keyword.put_new(:provider, :test)
    |> Keyword.merge(id: id)
    |> Map.new()
    |> then(&struct!(LLMDB.Model, &1))
  end
end

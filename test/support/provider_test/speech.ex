defmodule ReqLLM.ProviderTest.Speech do
  @moduledoc """
  Text-to-speech provider coverage tests.

  Exercises the top-level `ReqLLM.speak/3` API with fixture-backed recording and
  replay for raw binary audio responses.
  """

  import ExUnit.Assertions

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)

    quote bind_quoted: [provider: provider] do
      use ExUnit.Case, async: false

      import ExUnit.Case
      import ReqLLM.Test.Helpers

      alias ReqLLM.Test.ModelMatrix

      @moduletag :coverage
      @moduletag category: :speech
      @moduletag provider: provider
      @moduletag timeout: 120_000

      @provider provider
      @models ModelMatrix.models_for_provider(provider, operation: :speech)

      for model_spec <- @models do
        @model_spec model_spec

        describe "#{model_spec}" do
          if model_spec == "elevenlabs:eleven_flash_v2_5", do: @describetag(:architecture)

          @tag category: :speech
          @tag ReqLLM.Test.CompatibilityScenario.tag!(:speech_basic)
          @tag model: model_spec |> String.split(":", parts: 2) |> List.last()
          test "basic speech generation" do
            {:ok, result} =
              ReqLLM.speak(
                @model_spec,
                "Hello, this is a short fixture test.",
                fixture_opts(
                  @provider,
                  ReqLLM.Test.CompatibilityScenario.fixture!(:speech_basic),
                  ReqLLM.ProviderTest.Speech.options(@provider)
                )
              )

            ReqLLM.ProviderTest.Speech.assert_mp3(result)
          end

          @tag category: :speech
          @tag ReqLLM.Test.CompatibilityScenario.tag!(:speech_basic)
          @tag model: model_spec |> String.split(":", parts: 2) |> List.last()
          @tag :fixture_reuse
          test "detailed speech generation reuses the provider fixture" do
            {:ok, detailed} =
              ReqLLM.speak_detailed(
                @model_spec,
                "Hello, this is a short fixture test.",
                fixture_opts(
                  @provider,
                  ReqLLM.Test.CompatibilityScenario.fixture!(:speech_basic),
                  ReqLLM.ProviderTest.Speech.options(@provider)
                )
              )

            assert %ReqLLM.Speech.DetailedResult{} = detailed
            ReqLLM.ProviderTest.Speech.assert_mp3(detailed.result)
            assert detailed.call_metadata.provider == @provider
            assert detailed.call_metadata.status in 200..299

            if @provider == :trustedrouter do
              assert detailed.call_metadata.usage.total_cost > 0
            end
          end
        end
      end
    end
  end

  @doc false
  def assert_mp3(result) do
    assert result.format == "mp3"
    assert result.media_type == "audio/mpeg"
    assert is_binary(result.audio) and byte_size(result.audio) > 100

    assert match?(<<"ID3", _::binary>>, result.audio) or
             match?(<<0x7FF::11, _::bitstring>>, result.audio)
  end

  @doc false
  def options(:trustedrouter), do: [voice: "eve", output_format: :mp3]
  def options(:openai), do: [voice: "alloy", output_format: :mp3]
  def options(:elevenlabs), do: [voice: "21m00Tcm4TlvDq8ikWAM", output_format: :mp3]
  def options(_provider), do: []
end

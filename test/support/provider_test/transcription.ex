defmodule ReqLLM.ProviderTest.Transcription do
  @moduledoc """
  Speech-to-text provider coverage tests.

  Uses a deterministic local WAV sample so transcription fixtures can be
  recorded and replayed without generating audio during the test.
  """

  @sample_audio Path.expand("../audio/hello_world.wav", __DIR__)

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)

    quote bind_quoted: [provider: provider] do
      use ExUnit.Case, async: false

      import ExUnit.Case
      import ReqLLM.Test.Helpers

      alias ReqLLM.Test.ModelMatrix

      @moduletag :coverage
      @moduletag category: :transcription
      @moduletag provider: provider
      @moduletag timeout: 120_000

      @provider provider
      @models ModelMatrix.models_for_provider(provider, operation: :transcription)

      for model_spec <- @models do
        @model_spec model_spec

        describe "#{model_spec}" do
          if model_spec == "openrouter:elevenlabs/scribe-v2", do: @describetag(:architecture)

          @tag category: :transcription
          @tag ReqLLM.Test.CompatibilityScenario.tag!(:transcription_basic)
          @tag model: model_spec |> String.split(":", parts: 2) |> List.last()
          test "basic audio transcription" do
            {:ok, result} =
              ReqLLM.transcribe(
                @model_spec,
                {:binary, ReqLLM.ProviderTest.Transcription.sample_audio(), "audio/wav"},
                fixture_opts(
                  @provider,
                  ReqLLM.Test.CompatibilityScenario.fixture!(:transcription_basic),
                  language: "en"
                )
              )

            assert result.text =~ ~r/\bhello\W+world\b/i
          end

          @tag category: :transcription
          @tag ReqLLM.Test.CompatibilityScenario.tag!(:transcription_basic)
          @tag model: model_spec |> String.split(":", parts: 2) |> List.last()
          @tag :fixture_reuse
          test "detailed audio transcription reuses the provider fixture" do
            {:ok, detailed} =
              ReqLLM.transcribe_detailed(
                @model_spec,
                {:binary, ReqLLM.ProviderTest.Transcription.sample_audio(), "audio/wav"},
                fixture_opts(
                  @provider,
                  ReqLLM.Test.CompatibilityScenario.fixture!(:transcription_basic),
                  language: "en"
                )
              )

            assert %ReqLLM.Transcription.DetailedResult{} = detailed
            assert detailed.result.text =~ ~r/\bhello\W+world\b/i
            assert detailed.call_metadata.provider == @provider
            assert is_binary(detailed.call_metadata.model) and detailed.call_metadata.model != ""

            if @provider == :elevenlabs do
              assert detailed.result.language == "eng"
              assert [%{start_second: start, end_second: finish} | _] = detailed.result.segments
              assert is_number(start) and is_number(finish) and start >= 0 and start < finish
              duration = detailed.result.duration_in_seconds
              assert is_number(duration) and duration >= finish
            end
          end
        end
      end
    end
  end

  @doc false
  def sample_audio do
    File.read!(@sample_audio)
  end
end

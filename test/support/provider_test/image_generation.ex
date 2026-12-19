defmodule ReqLLM.ProviderTest.ImageGeneration do
  @moduledoc """
  Image generation provider coverage tests.

  Exercises the top-level `ReqLLM.generate_image/3` API with fixture-backed
  recording and replay.
  """

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)

    quote bind_quoted: [provider: provider] do
      use ExUnit.Case, async: false

      import ExUnit.Case
      import ReqLLM.Test.Helpers

      alias ReqLLM.Test.ModelMatrix

      @moduletag :coverage
      @moduletag category: :image
      @moduletag provider: provider
      @moduletag timeout: 180_000

      @provider provider
      @models ModelMatrix.models_for_provider(provider, operation: :image)

      for model_spec <- @models do
        @model_spec model_spec

        describe "#{model_spec}" do
          if model_spec == "xai:grok-imagine-image", do: @describetag(:architecture)

          @tag category: :image
          @tag ReqLLM.Test.CompatibilityScenario.tag!(:image_basic)
          @tag model: model_spec |> String.split(":", parts: 2) |> List.last()
          test "basic image generation" do
            {:ok, response} =
              ReqLLM.generate_image(
                @model_spec,
                ReqLLM.ProviderTest.ImageGeneration.prompt(@provider),
                fixture_opts(
                  @provider,
                  ReqLLM.Test.CompatibilityScenario.fixture!(:image_basic),
                  ReqLLM.ProviderTest.ImageGeneration.provider_opts(@provider)
                )
              )

            images = ReqLLM.Response.images(response)

            refute Enum.empty?(images)

            Enum.each(images, fn part ->
              assert part.type in [:image, :image_url]

              case part.type do
                :image ->
                  assert is_binary(part.data) and byte_size(part.data) > 0
                  assert is_binary(part.media_type) and part.media_type != ""

                :image_url ->
                  assert is_binary(part.url) and part.url =~ ~r/^https?:\/\//
              end
            end)
          end

          if provider in [:openai, :azure] do
            @tag category: :image
            @tag ReqLLM.Test.CompatibilityScenario.tag!(:image_streaming)
            @tag model: model_spec |> String.split(":", parts: 2) |> List.last()
            test "streaming image generation with partial frames" do
              {:ok, stream_response} =
                ReqLLM.stream_image(
                  @model_spec,
                  ReqLLM.ProviderTest.ImageGeneration.prompt(@provider),
                  fixture_opts(
                    @provider,
                    ReqLLM.Test.CompatibilityScenario.fixture!(:image_streaming),
                    Keyword.merge(ReqLLM.ProviderTest.ImageGeneration.provider_opts(@provider),
                      partial_images: 2,
                      quality: :low,
                      size: "1024x1024"
                    )
                  )
                )

              assert %ReqLLM.StreamResponse{} = stream_response

              chunks = Enum.to_list(stream_response.stream)
              image_chunks = Enum.filter(chunks, &(&1.type == :content_part))

              {partials, finals} =
                Enum.split_with(image_chunks, & &1.content_part.metadata[:partial?])

              assert length(partials) <= 2

              partials
              |> Enum.with_index()
              |> Enum.each(fn {chunk, index} ->
                assert chunk.metadata[:stream_only?] == true
                assert chunk.content_part.metadata[:partial_image_index] == index
                assert chunk.content_part.type == :image
                assert byte_size(chunk.content_part.data) > 0
              end)

              assert [final] = finals
              refute Map.has_key?(final.metadata, :stream_only?)
              assert final.content_part.type == :image
              assert byte_size(final.content_part.data) > 0

              if @provider == :openai do
                assert final.content_part.media_type == "image/jpeg"
                assert <<0xFF, 0xD8, 0xFF, _::binary>> = final.content_part.data
              else
                assert final.content_part.media_type == "image/png"
              end

              assert [terminal] =
                       Enum.filter(chunks, &(&1.type == :meta and &1.metadata[:terminal?]))

              assert terminal.metadata[:finish_reason] == :stop
              assert terminal.metadata[:usage][:image_usage][:generated][:count] == 1

              {:ok, response} =
                ReqLLM.StreamResponse.to_response(%{stream_response | stream: chunks})

              assert [%ReqLLM.Message.ContentPart{type: :image} = image] =
                       ReqLLM.Response.images(response)

              assert image.metadata[:partial?] == false
              assert response.usage[:image_usage][:generated][:count] == 1
              assert response.finish_reason == :stop
            end
          end
        end
      end
    end
  end

  @doc false
  def prompt(:google), do: "A simple blue square on a white background"
  def prompt(:xai), do: "A simple green square on a white background"
  def prompt(_provider), do: "A simple red square on a white background"

  @azure_fixture_base_url "https://fixture.openai.azure.com/openai/v1"

  @doc false
  def provider_opts(:openai), do: [quality: :low, size: "1024x1024", output_format: :jpeg]

  def provider_opts(:azure) do
    opts =
      case ReqLLM.Test.Env.fixtures_mode() do
        :record -> []
        :replay -> [api_key: "fixture-api-key", base_url: @azure_fixture_base_url]
      end

    case System.get_env("AZURE_IMAGE_DEPLOYMENT") do
      nil -> opts
      deployment -> Keyword.put(opts, :deployment, deployment)
    end
  end

  def provider_opts(_provider), do: []
end

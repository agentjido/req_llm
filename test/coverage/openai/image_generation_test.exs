defmodule ReqLLM.Coverage.OpenAI.ImageGenerationTest do
  use ReqLLM.ProviderTest.ImageGeneration, provider: :openai

  @edit_model ReqLLM.Test.Models.spec!(:openai_image_generation)
  if @edit_model in @models do
    @tag model: ReqLLM.Test.Models.id!(:openai_image_generation)
    test "multipart image edits return a full-size PNG" do
      source = File.read!(Path.expand("../../support/images/red.png", __DIR__))

      opts =
        fixture_opts("image_edit",
          source_image: source,
          source_image_media_type: "image/png",
          output_format: :png,
          quality: :low,
          size: "1024x1024"
        )

      assert {:ok, response} =
               ReqLLM.generate_image(
                 @edit_model,
                 "Add a small blue circle in the center.",
                 opts
               )

      assert [%{type: :image, media_type: "image/png", data: data}] =
               ReqLLM.Response.images(response)

      assert <<0x89, "PNG", 13, 10, 26, 10, 13::32, "IHDR", 1024::32, 1024::32, _::binary>> = data
    end
  end
end

defmodule ReqLLM.Providers.Google.ImageRequestEncodingTest do
  @moduledoc """
  Google image request bodies for Imagen `:predict` and Gemini image models.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google

  @imagen "google:imagen-4.0-generate-001"

  describe "Imagen prompts" do
    test "joins the user prompt with role-labelled system and assistant text" do
      context =
        Context.new([
          Context.system("Photorealistic"),
          Context.user([
            ContentPart.text("A fox in snow"),
            ContentPart.image(<<1, 2, 3>>, "image/png")
          ]),
          Context.assistant("Earlier draft was too dark"),
          Context.user([ContentPart.image(<<4>>, "image/png")])
        ])

      body = encode_image(@imagen, "ignored", context: context)

      assert body["instances"] == [
               %{
                 "prompt" =>
                   "system: Photorealistic\n\nA fox in snow\n\nassistant: Earlier draft was too dark"
               }
             ]
    end

    test "rejects a context without any text" do
      context = Context.new([Context.user([ContentPart.image(<<1>>, "image/png")])])
      {:ok, request} = Google.prepare_request(:image, @imagen, "unused", context: context)

      error = assert_raise ReqLLM.Error.Invalid.Parameter, fn -> Google.encode_body(request) end
      assert error.parameter == "Google Imagen models require a text prompt"
    end
  end

  describe "Imagen parameters" do
    test "omits sampleCount unless n was given and maps a 2048 square size to 2K" do
      body = encode_image(@imagen, "A lighthouse", size: {2048, 2048}, output_format: :webp)

      assert body["parameters"] == %{
               "aspectRatio" => "1:1",
               "sampleImageSize" => "2K",
               "outputOptions" => %{"mimeType" => "image/webp"}
             }
    end

    test "sends no sample size for sizes Imagen does not name" do
      body = encode_image(@imagen, "A lighthouse", size: "1600x1200", output_format: :jpeg)

      assert body["parameters"] == %{
               "aspectRatio" => "4:3",
               "outputOptions" => %{"mimeType" => "image/jpeg"}
             }
    end

    test "leaves the aspect ratio unset for a size it cannot parse" do
      body = encode_image(@imagen, "A lighthouse", size: "large")

      assert body["parameters"] == %{"outputOptions" => %{"mimeType" => "image/png"}}
    end

    test "an explicit aspect ratio wins over the size" do
      body = encode_image(@imagen, "A lighthouse", size: {1600, 900}, aspect_ratio: "1:1")

      assert body["parameters"]["aspectRatio"] == "1:1"
    end
  end

  describe "Gemini image models" do
    test "normalizes atom response modalities to Gemini enums" do
      body =
        encode_image("google:gemini-2.5-flash-image", "A boat",
          provider_options: [response_modalities: [:image, :text]]
        )

      assert body["generationConfig"]["responseModalities"] == ["IMAGE", "TEXT"]
    end

    test "builds contents from OpenAI-format messages and drops malformed image options" do
      body =
        %Req.Request{
          options: [
            operation: :image,
            model: "gemini-2.5-flash-image",
            messages: [%{"role" => "user", "content" => "A boat"}],
            aspect_ratio: :square,
            response_modalities: "IMAGE"
          ]
        }
        |> Google.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert body == %{"contents" => [%{"role" => "user", "parts" => [%{"text" => "A boat"}]}]}
    end
  end

  defp encode_image(model, prompt, opts) do
    {:ok, request} = Google.prepare_request(:image, model, prompt, opts)
    request |> Google.encode_body() |> ReqLLM.Test.Helpers.json_body()
  end
end

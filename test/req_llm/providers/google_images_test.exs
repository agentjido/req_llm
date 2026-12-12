defmodule ReqLLM.Providers.GoogleImagesTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers,
    only: [decoded_request_body: 1, http_request: 1, http_response: 2]

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Google
  alias ReqLLM.Response

  test "inline data uses a valid snake case MIME type if the other key is invalid" do
    part = %{
      "inline_data" => %{
        "data" => Base.encode64("image"),
        "mimeType" => nil,
        "mime_type" => "image/webp"
      }
    }

    body = %{"candidates" => [%{"content" => %{"parts" => [part]}}]}
    response = Google.ImageDecoder.decode_image_response(Request.new(), "model", body)
    assert [%{type: :image, data: "image", media_type: "image/webp"}] = response.message.content
    assert response.provider_meta == %{"google" => %{}}
  end

  test "build_body/4 builds generateContent image request JSON" do
    context = %Context{
      messages: [
        %ReqLLM.Message{role: :user, content: "A cat in space"}
      ]
    }

    body =
      :image
      |> Google.build_body("gemini-2.0-flash-exp-image-generation", context,
        n: 2,
        aspect_ratio: "1:1",
        output_format: :png,
        image_n_provided: true
      )
      |> decoded_request_body()

    assert get_in(body, ["generationConfig", "responseModalities"]) == nil
    assert get_in(body, ["generationConfig", "imageConfig", "aspectRatio"]) == "1:1"
    assert get_in(body, ["generationConfig", "candidateCount"]) == 2

    assert get_in(body, ["contents", Access.at(0), "parts", Access.at(0), "text"]) ==
             "A cat in space"

    assert get_in(body, ["contents", Access.at(0), "role"]) == "user"
  end

  test "prepare_request/4 uses predict endpoint for Imagen models" do
    {:ok, model} = ReqLLM.model("google:imagen-4.0-generate-001")

    {:ok, %Request{} = request} =
      Google.prepare_request(
        :image,
        model,
        "A cat in space",
        n: 2,
        size: "1024x1024",
        output_format: :jpeg
      )

    assert request.url == "/models/imagen-4.0-generate-001:predict"

    body = decoded_request_body(request)

    assert body["instances"] == [%{"prompt" => "A cat in space"}]
    assert get_in(body, ["parameters", "sampleCount"]) == 2
    assert get_in(body, ["parameters", "aspectRatio"]) == "1:1"
    assert get_in(body, ["parameters", "sampleImageSize"]) == "1K"
    assert get_in(body, ["parameters", "outputOptions", "mimeType"]) == "image/jpeg"
  end

  test "prepare_request/4 rejects n for gemini image models" do
    {:ok, model} = ReqLLM.model("google:gemini-2.5-flash-image")

    assert {:error, _} =
             Google.prepare_request(
               :image,
               model,
               "A prompt",
               n: 2
             )
  end

  test "build_body/4 omits generationConfig when no image options are set" do
    context = %Context{
      messages: [
        %ReqLLM.Message{role: :user, content: "A cat in space"}
      ]
    }

    body =
      :image
      |> Google.build_body("gemini-2.0-flash-exp-image-generation", context, [])
      |> decoded_request_body()

    assert is_nil(body["generationConfig"])
  end

  test "prepare_request/4 normalizes image response modalities to Gemini enums" do
    {:ok, model} = ReqLLM.model("google:gemini-2.5-flash-image")

    {:ok, request} =
      Google.prepare_request(
        :image,
        model,
        "Generate an image",
        response_modalities: ["Image"]
      )

    body = decoded_request_body(request)

    assert Request.get_private(request, :options)[:response_modalities] == ["IMAGE"]
    assert get_in(body, ["generationConfig", "responseModalities"]) == ["IMAGE"]
  end

  test "prepare_request/4 normalizes multiple image response modalities" do
    {:ok, model} = ReqLLM.model("google:gemini-2.5-flash-image")

    {:ok, request} =
      Google.prepare_request(
        :image,
        model,
        "Describe and draw something",
        response_modalities: ["Text", "Image"]
      )

    body = decoded_request_body(request)

    assert Request.get_private(request, :options)[:response_modalities] == ["TEXT", "IMAGE"]
    assert get_in(body, ["generationConfig", "responseModalities"]) == ["TEXT", "IMAGE"]
  end

  test "prepare_request/4 passes google_thinking_level into generationConfig.thinkingConfig" do
    {:ok, model} = ReqLLM.model("google:gemini-3.1-flash-image")

    {:ok, request} =
      Google.prepare_request(
        :image,
        model,
        "A cat in space",
        provider_options: [google_thinking_level: :high]
      )

    body = decoded_request_body(request)

    assert get_in(body, ["generationConfig", "thinkingConfig", "thinkingLevel"]) == "high"
  end

  test "decode_response/2 converts inlineData to ContentPart.image" do
    req =
      http_request(
        url: "/models/gemini-2.0-flash-exp-image-generation:generateContent",
        private: %{operation: :image, context: %Context{messages: []}},
        options: %{model: "gemini-2.0-flash-exp-image-generation"}
      )

    resp =
      http_response(200, %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{
                  "inlineData" => %{
                    "mimeType" => "image/png",
                    "data" => Base.encode64("xyz")
                  }
                }
              ]
            }
          },
          %{
            "content" => %{
              "parts" => [
                %{
                  "inlineData" => %{
                    "mimeType" => "image/png",
                    "data" => Base.encode64("abc")
                  }
                }
              ]
            }
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 1,
          "candidatesTokenCount" => 1,
          "totalTokenCount" => 2
        }
      })

    assert {:ok, %Response{} = response} = Google.decode_response(req, resp)
    assert Response.image_data(response) == "xyz"
    assert Enum.map(Response.images(response), & &1.data) == ["xyz", "abc"]
    assert Response.usage(response)[:total_tokens] == 2
  end

  test "decode_response/2 converts Imagen predictions to ContentPart.image" do
    req =
      http_request(
        url: "/models/imagen-4.0-generate-001:predict",
        private: %{operation: :image, context: %Context{messages: []}},
        options: %{model: "imagen-4.0-generate-001"}
      )

    resp =
      http_response(200, %{
        "predictions" => [
          %{
            "mimeType" => "image/png",
            "bytesBase64Encoded" => Base.encode64("xyz")
          },
          %{
            "mimeType" => "image/jpeg",
            "bytesBase64Encoded" => Base.encode64("abc")
          }
        ],
        "positivePromptSafetyAttributes" => %{
          "categories" => ["Violence"],
          "scores" => [0.1]
        }
      })

    assert {:ok, %Response{} = response} = Google.decode_response(req, resp)
    assert Response.image_data(response) == "xyz"
    assert Enum.map(Response.images(response), & &1.data) == ["xyz", "abc"]

    assert get_in(response.provider_meta, ["google", "positivePromptSafetyAttributes"]) == %{
             "categories" => ["Violence"],
             "scores" => [0.1]
           }
  end
end

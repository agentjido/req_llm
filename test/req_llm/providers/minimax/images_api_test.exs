defmodule ReqLLM.Providers.Minimax.ImagesAPITest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.Minimax.ImagesAPI

  @option_keys [
    :model,
    :prompt,
    :n,
    :size,
    :aspect_ratio,
    :response_format,
    :seed,
    :provider_options,
    :context
  ]

  defp encode(opts) do
    Req.new(url: ImagesAPI.path())
    |> Req.Request.register_options(@option_keys)
    |> Req.Request.merge_options([model: "image-01", prompt: "A lighthouse"] ++ opts)
    |> ImagesAPI.encode_body()
    |> ReqLLM.Test.Helpers.json_body()
  end

  defp decode(status, body) do
    req =
      Req.new(url: ImagesAPI.path())
      |> Req.Request.register_options([:model, :context])
      |> Req.Request.merge_options(model: "image-01", context: %Context{messages: []})

    {_req, result} = ImagesAPI.decode_response({req, %Req.Response{status: status, body: body}})
    result
  end

  describe "encode_body" do
    test "defaults to base64 output and passes string response formats through" do
      assert encode([])["response_format"] == "base64"
      assert encode(response_format: :url)["response_format"] == "url"
      assert encode(response_format: "url")["response_format"] == "url"
    end

    test "reads provider options given as a map" do
      body =
        encode(
          provider_options: %{
            prompt_optimizer: false,
            subject_reference: [
              %{type: "character", image_file: "https://example.com/a.jpg"},
              [image_file: "https://example.com/b.jpg"]
            ]
          }
        )

      assert body["prompt_optimizer"] == false

      assert body["subject_reference"] == [
               %{"type" => "character", "image_file" => "https://example.com/a.jpg"},
               %{"type" => "character", "image_file" => "https://example.com/b.jpg"}
             ]
    end

    test "ignores subject references and options of the wrong type" do
      body =
        encode(
          n: "2",
          aspect_ratio: 1.5,
          provider_options: [prompt_optimizer: "yes", subject_reference: "face.jpg"]
        )

      refute Map.has_key?(body, "n")
      refute Map.has_key?(body, "aspect_ratio")
      refute Map.has_key?(body, "prompt_optimizer")
      refute Map.has_key?(body, "subject_reference")
    end

    test "converts an atom aspect ratio to a string" do
      assert encode(aspect_ratio: :"3:4")["aspect_ratio"] == "3:4"
    end

    test "sends neither dimensions nor aspect ratio for unparseable sizes" do
      for size <- ["large", "1024xwide", "x768"] do
        body = encode(size: size)

        refute Map.has_key?(body, "aspect_ratio"), "unexpected aspect_ratio for #{size}"
        refute Map.has_key?(body, "width")
        refute Map.has_key?(body, "height")
      end
    end
  end

  describe "decode_response" do
    test "non-200 responses become MiniMax Images API errors" do
      for body <- [%{"message" => "overloaded"}, "<html>Bad Gateway</html>"] do
        assert %ReqLLM.Error.API.Response{
                 reason: "MiniMax Images API error",
                 status: 503,
                 response_body: ^body
               } = decode(503, body)
      end
    end

    test "detects GIF bytes and falls back to octet-stream for unknown bytes" do
      gif87 = "GIF87a-frames"
      gif89 = "GIF89a-frames"
      unknown = "plain bytes"

      %Req.Response{body: response} =
        decode(200, %{
          "data" => %{"image_base64" => Enum.map([gif87, gif89, unknown], &Base.encode64/1)}
        })

      assert Enum.map(ReqLLM.Response.images(response), &{&1.data, &1.media_type}) == [
               {gif87, "image/gif"},
               {gif89, "image/gif"},
               {unknown, "application/octet-stream"}
             ]

      assert response.usage.image_usage.generated.count == 3
    end

    test "skips non-string items and reports no usage for an empty result" do
      %Req.Response{body: response} =
        decode(200, %{"data" => %{"image_urls" => [nil, 3], "image_base64" => [%{}]}})

      assert response.message.content == []
      assert response.usage == nil
      assert response.finish_reason == :stop
    end
  end

  test "image generation does not stream" do
    assert ImagesAPI.decode_stream_event(%{data: %{}}, nil) == []

    assert {:error,
            %ReqLLM.Error.Invalid.Parameter{parameter: "streaming not supported for :image"}} =
             ImagesAPI.attach_stream(nil, nil, [], ReqLLM.Finch)
  end
end

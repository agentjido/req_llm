defmodule ReqLLM.Images.OpenAICompatibleCodecTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Images.OpenAICompatible
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response

  @model %LLMDB.Model{id: "gpt-image-1.5", provider: :openai}

  describe "build_generation_body/1" do
    test "sends response_format only for DALL-E models, defaulting to b64_json" do
      for {format, expected} <- [
            {nil, "b64_json"},
            {:url, "url"},
            {"url", "url"},
            {7, "b64_json"}
          ] do
        body = OpenAICompatible.build_generation_body(model: "dall-e-3", response_format: format)
        assert body["response_format"] == expected
      end

      refute Map.has_key?(
               OpenAICompatible.build_generation_body(
                 model: "gpt-image-1",
                 response_format: :url
               ),
               "response_format"
             )

      refute Map.has_key?(
               OpenAICompatible.build_generation_body(%{model: nil, response_format: :url}),
               "response_format"
             )
    end

    test "encodes tuple and string sizes and drops anything else" do
      assert OpenAICompatible.build_generation_body(model: "gpt-image-1", size: {1536, 1024})[
               "size"
             ] == "1536x1024"

      assert OpenAICompatible.build_generation_body(model: "gpt-image-1", size: "1024x1536")[
               "size"
             ] == "1024x1536"

      refute Map.has_key?(
               OpenAICompatible.build_generation_body(model: "gpt-image-1", size: 1024),
               "size"
             )
    end

    test "stringifies atom options and drops values that are neither atoms nor strings" do
      body =
        OpenAICompatible.build_generation_body(
          model: "gpt-image-1",
          prompt: "A fox",
          quality: :high,
          user: "user-1",
          background: :transparent,
          moderation: 3
        )

      assert body["quality"] == "high"
      assert body["user"] == "user-1"
      assert body["background"] == "transparent"
      assert body["n"] == 1
      refute Map.has_key?(body, "moderation")
    end

    test "sends every supported output format and ignores unknown values" do
      for {format, expected} <- [
            {:png, "png"},
            {:jpeg, "jpeg"},
            {:webp, "webp"},
            {"avif", "avif"}
          ] do
        body = OpenAICompatible.build_generation_body(model: "gpt-image-1", output_format: format)
        assert body["output_format"] == expected
      end

      refute Map.has_key?(
               OpenAICompatible.build_generation_body(model: "gpt-image-1", output_format: 1),
               "output_format"
             )
    end
  end

  describe "edit_image_form_multipart/1" do
    test "names uploaded parts after their media type" do
      for {media_type, extension} <- [
            {"image/jpeg", "jpg"},
            {"image/jpg", "jpg"},
            {"image/webp", "webp"},
            {"image/gif", "png"}
          ] do
        form =
          OpenAICompatible.edit_image_form_multipart(
            model: "gpt-image-1",
            prompt: "Edit",
            source_image: "bytes",
            source_image_media_type: media_type,
            mask: "mask-bytes",
            mask_media_type: media_type
          )

        {"bytes", image_opts} = form[:image]
        {"mask-bytes", mask_opts} = form[:mask]
        assert image_opts[:filename] == "source_image.#{extension}"
        assert image_opts[:content_type] == media_type
        assert mask_opts[:filename] == "mask.#{extension}"
      end
    end
  end

  describe "image_edit?/1 and image_context/2" do
    test "treats a map with a source image as an edit" do
      assert OpenAICompatible.image_edit?(%{source_image: "bytes"})
      refute OpenAICompatible.image_edit?(%{source_image: nil})
      refute OpenAICompatible.image_edit?(%{})
    end

    test "uses a context passed in the options instead of the prompt argument" do
      context = Context.new([Context.user("A red fox")])

      assert {:ok, ^context, "A red fox"} =
               OpenAICompatible.image_context("ignored prompt", context: context)
    end

    test "takes the prompt from string content and rejects messages without text" do
      context = %Context{messages: [%ReqLLM.Message{role: :user, content: "  A blue whale  "}]}

      assert {:ok, _context, "A blue whale"} =
               OpenAICompatible.image_context(nil, context: context)

      no_text = %Context{messages: [%ReqLLM.Message{role: :user, content: nil}]}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               OpenAICompatible.image_context(nil, context: no_text)

      assert message =~ "non-empty user text prompt"
    end
  end

  describe "decode_response/1" do
    test "returns an API error carrying the status and body for non-2xx responses" do
      body = %{"error" => %{"message" => "content policy"}}

      {_req, error} =
        OpenAICompatible.decode_response({request(), %Req.Response{status: 400, body: body}})

      assert %ReqLLM.Error.API.Response{status: 400, response_body: ^body} = error
      assert error.reason == "Images API error"
    end

    test "decodes URL results with their revised prompt and skips unknown items" do
      body = %{
        "data" => [
          %{"url" => "https://images.example/1.png", "revised_prompt" => "A calm sea"},
          %{"url" => "https://images.example/2.png"},
          %{"unexpected" => true}
        ]
      }

      {_req, resp} =
        OpenAICompatible.decode_response({request(), %Req.Response{status: 200, body: body}})

      assert [first, second] = resp.body.message.content
      assert %ContentPart{type: :image_url, url: "https://images.example/1.png"} = first
      assert first.metadata == %{revised_prompt: "A calm sea"}
      assert second.metadata == %{}
      assert resp.body.usage.image_usage.generated.count == 2
    end

    test "decodes a JSON-encoded binary body" do
      body = Jason.encode!(%{"data" => [%{"b64_json" => Base.encode64("png")}]})

      {_req, resp} =
        OpenAICompatible.decode_response({request(), %Req.Response{status: 201, body: body}})

      assert Response.image_data(resp.body) == "png"
    end

    test "bills tuple sizes and DALL-E quality names in the normalized size class" do
      for {size, quality, expected} <- [
            {{1536, 1024}, :hd, "1536x1024:high"},
            {" 1024X1792 ", "standard", "1024x1792:medium"},
            {"auto", "HD", "1024x1024:high"},
            {nil, "ultra", "1024x1024:medium"},
            {123, 4, "1024x1024:medium"}
          ] do
        {_req, resp} =
          OpenAICompatible.decode_response(
            {request(size: size, quality: quality),
             %Req.Response{status: 200, body: %{"data" => [%{"b64_json" => Base.encode64("x")}]}}}
          )

        assert resp.body.usage.image_usage.generated.size_class == expected
      end
    end

    test "falls back to the requested size when the response echoes a blank size" do
      {_req, resp} =
        OpenAICompatible.decode_response(
          {request(size: "1536x1024", quality: :low),
           %Req.Response{
             status: 200,
             body: %{"size" => "  ", "data" => [%{"b64_json" => Base.encode64("x")}]}
           }}
        )

      assert resp.body.usage.image_usage.generated.size_class == "1536x1024:low"
    end

    test "keeps only integer token counts from the usage block" do
      body = %{
        "data" => [%{"b64_json" => Base.encode64("x")}],
        "usage" => %{"input_tokens" => 10, "output_tokens" => "20", "total_tokens" => nil}
      }

      {_req, resp} =
        OpenAICompatible.decode_response({request(), %Req.Response{status: 200, body: body}})

      assert resp.body.usage.input_tokens == 10
      refute Map.has_key?(resp.body.usage, :output_tokens)
      refute Map.has_key?(resp.body.usage, :total_tokens)
    end

    test "reports no usage when the response carries neither images nor token counts" do
      {_req, resp} =
        OpenAICompatible.decode_response(
          {request(), %Req.Response{status: 200, body: %{"data" => []}}}
        )

      assert resp.body.message.content == []
      assert resp.body.usage == nil
    end
  end

  describe "decode_stream_event/2 errors" do
    test "takes the error message from the most specific field available" do
      for {data, message} <- [
            {%{"type" => "error", "message" => "flagged"}, "flagged"},
            {%{"type" => "error", "code" => "rate_limit"}, "rate_limit"},
            {%{"type" => "error"}, "image stream error"}
          ] do
        assert [%ReqLLM.StreamChunk{type: :meta, metadata: metadata}] =
                 OpenAICompatible.decode_stream_event(%{data: data}, @model)

        assert metadata == %{terminal?: true, finish_reason: :error, error: message}
      end
    end
  end

  defp request(opts \\ []) do
    options =
      Map.merge(
        %{model: "gpt-image-1.5", context: %Context{messages: []}},
        Map.new(opts)
      )

    %Req.Request{options: options, private: %{model: @model}}
  end
end

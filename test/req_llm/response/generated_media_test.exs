defmodule ReqLLM.Response.GeneratedMediaTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api
  import ReqLLM.Test.GeneratedMediaHelpers
  alias ReqLLM.{Context, Message, Response}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.{Anthropic, Google, OpenAI, OpenRouter}

  @url "https://example.invalid/chart?token=synthetic"
  @citation %{"type" => "container_file_citation", "file_id" => "report", "container_id" => "a"}
  @model %LLMDB.Model{
    provider: :openai,
    id: "gpt-5",
    extra: %{wire: %{protocol: "openai_responses"}}
  }

  defp response(parts, meta \\ %{}) do
    history = [%Message{role: :user, content: [ContentPart.file_id("input")]}]

    %Response{
      id: "test",
      model: "test",
      context: Context.new(history),
      message: %Message{role: :assistant, content: parts},
      provider_meta: meta
    }
  end

  defp origin(part), do: get_in(part.metadata, ["req_llm", "generated_media"])

  test "only the current assistant turn supplies direct parts" do
    response = response([ContentPart.text("ok")])
    assert [] == Response.generated_media(response)
    assert [] == Response.generated_media(%{response | message: nil})
    assert [] == Response.generated_media(%{response | message: hd(response.context.messages)})

    assert [] ==
             Response.generated_media(
               response([ContentPart.image("a", "image/png", %{thought: true})])
             )
  end

  test "preserves explicit file ownership and distinct remote handles" do
    file =
      ContentPart.owned_file_id("same", :openai, size: 123, expires_at: "2030-01-01T00:00:00Z")

    other = ContentPart.owned_file_id("same", :google)
    url = ContentPart.video_url(@url)
    parts = [file, file, other, url, url, ContentPart.video_url(@url <> "2")]
    assert [one, two, first, second] = Response.generated_media(response(parts))
    assert ContentPart.provider_file_reference(one) == ContentPart.provider_file_reference(file)
    assert ContentPart.provider_file_reference(two) == ContentPart.provider_file_reference(other)
    assert first.url == @url
    assert second.url == @url <> "2"
  end

  test "the same owned ID in different containers stays separate" do
    parts =
      for container <- ["a", "a", "b"] do
        ContentPart.owned_file_id("same", :openai, provider_metadata: %{container_id: container})
      end

    assert [first, second] = Response.generated_media(response(parts))
    assert origin(first)["container_id"] == "a"
    assert origin(second)["container_id"] == "b"
  end

  test "large equal binaries remain distinct and repeated citations use one position" do
    image = ContentPart.image(:binary.copy(<<1>>, 1_048_576))
    citations = List.duplicate(@citation, 999) ++ [Map.put(@citation, "filename", "report.csv")]
    response = response([image, image], %{"annotations" => citations})
    assert [a, b, csv] = Response.generated_media(response)
    assert a.data == b.data
    assert csv.filename == "report.csv"
    assert csv.media_type == "application/octet-stream"
  end

  for {prefix, result_type} <- [
        {"code_execution", "code_execution_result"},
        {"code_execution", "encrypted_code_execution_result"},
        {"bash_code_execution", "bash_code_execution_result"}
      ] do
    test "file-only #{result_type} leaves replay intact" do
      model = %LLMDB.Model{provider: :anthropic, id: "claude-sonnet-4-5"}

      files =
        for id <- ["a", "", "b", "a"],
            do: %{"type" => unquote(prefix) <> "_output", "file_id" => id}

      block = %{
        "type" => unquote(prefix) <> "_tool_result",
        "tool_use_id" => "srv",
        "content" => %{
          "type" => unquote(result_type),
          "content" => files ++ [%{"file_id" => "ignore"}]
        }
      }

      {:ok, response} =
        Anthropic.Response.decode_response(
          %{"content" => [block], "stop_reason" => "end_turn"},
          model
        )

      assert [%{file_id: "a"} = part, %{file_id: "b"}] = Response.generated_media(response)
      assert origin(part)["tool_use_id"] == "srv"
      refute ContentPart.owned_file?(part)
      assert Response.files(response) == []

      assert [%{content: [^block]}] =
               Anthropic.Context.encode_request(response.context, model).messages

      events = [
        %{"type" => "content_block_start", "index" => 0, "content_block" => block},
        %{"type" => "content_block_stop", "index" => 0},
        %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}},
        %{"type" => "message_stop"}
      ]

      assert_parity(response, fn -> stream(Anthropic, model, events) end)
    end
  end

  test "ignores unrelated tools, errors, input citations and invalid references" do
    block = %{
      "type" => "code_execution_tool_result",
      "content" => %{"type" => "code_execution_tool_result_error", "file_id" => "ignore"}
    }

    parts = [
      ContentPart.provider_block(:anthropic, block),
      ContentPart.provider_block(:google, block)
    ]

    citations = [
      %{"type" => "file_citation", "file_id" => "input"},
      %{"type" => "url_citation", "url" => @url},
      Map.delete(@citation, "container_id")
    ]

    assert [] == Response.generated_media(response(parts, %{"annotations" => citations}))
  end

  test "uses only completed interpreter images and scoped citations with original offsets" do
    citations = [
      Map.put(@citation, "start_index", 1),
      Map.put(@citation, "start_index", 2),
      %{@citation | "container_id" => "b"}
    ]

    message = %{
      "type" => "message",
      "role" => "assistant",
      "id" => "msg",
      "content" => [%{"type" => "output_text", "text" => "a b c", "annotations" => citations}]
    }

    tool = %{
      "type" => "code_interpreter_call",
      "id" => "ci",
      "status" => "completed",
      "container_id" => "a",
      "outputs" => [
        %{"type" => "image", "url" => @url},
        %{"type" => "logs", "url" => @url <> "log"}
      ]
    }

    body = %{"id" => "r", "status" => "completed", "output" => [tool, message]}
    response = decode(OpenAI.ResponsesAPI, @model, body)
    assert [image, first, second] = Response.generated_media(response)
    assert image.url == @url
    assert origin(image)["source"] == "tool_output"
    assert origin(first)["source"] == "container_citation"
    assert Enum.map([first, second], &origin(&1)["container_id"]) == ["a", "b"]
    assert response.provider_meta["annotations"] == citations
    assert Response.files(response) == []
    assert Response.images(response) == []

    assert_parity(response, fn ->
      stream(OpenAI, @model, [%{"type" => "response.completed", "response" => body}])
    end)

    assert [] ==
             Response.generated_media(
               response([], %{
                 "code_interpreter" => %{"items" => [%{tool | "status" => "failed"}]}
               })
             )
  end

  test "distinguishes inline bytes and URLs in Interactions without rewriting the original IDs" do
    model = %LLMDB.Model{provider: :google, id: "gemini-3-pro-image"}

    media =
      for type <- ["image", "audio", "video", "document"], key <- ["uri", "data"] do
        %{
          "type" => type,
          key => if(key == "uri", do: "https://example.invalid/#{type}", else: "AQI=")
        }
      end

    body = %{
      "id" => "i",
      "status" => "completed",
      "steps" => [%{"type" => "model_output", "content" => media}]
    }

    {:ok, response} =
      Google.InteractionsAPI.Decoder.decode_interaction_body(body, model, Context.new([]))

    parts = Response.generated_media(response)
    assert length(parts) == 8
    assert Enum.count(parts, &is_binary(&1.url)) == 4
    assert Enum.count(parts, &(&1.data == <<1, 2>>)) == 4
    assert Enum.all?(parts, &is_nil(&1.file_id))
    assert Enum.count(Response.files(response), &is_binary(&1.file_id)) == 3
  end

  test "Interactions preserves opaque file IDs and converts only remote URIs to URLs" do
    parts =
      for id <- ["files/abc", "gs://bucket/clip"] do
        ContentPart.file_id(id, "video/mp4", %{interactions_type: "video"})
      end

    assert [%{file_id: "files/abc", url: nil}, %{file_id: nil, url: "gs://bucket/clip"}] =
             Response.generated_media(response(parts))
  end

  test "OpenRouter repetitions stay in images/1 but appear once in generated media" do
    model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-3-pro-image"}

    images =
      for url <- ["data:image/png;base64,AQI=", @url, @url],
          do: %{"type" => "image_url", "image_url" => %{"url" => url}}

    message = %{"role" => "assistant", "images" => images}

    body = %{
      "id" => "r",
      "model" => model.id,
      "choices" => [%{"message" => message, "finish_reason" => "stop"}]
    }

    response = decode(OpenRouter, model, body)
    assert [%{data: <<1, 2>>}, %{url: @url}] = Response.generated_media(response)
    assert length(Response.images(response)) == 3
    delta = %{"choices" => [%{"delta" => message, "finish_reason" => "stop"}]}
    assert_parity(response, fn -> stream(OpenRouter, model, [delta]) end)
  end

  test "xAI JPEG output corrects the generated copy and preserves the original response" do
    bytes = <<255, 216, 255, 224, 0, 16, "JFIF", 0>>
    body = %{"data" => [%{"b64_json" => Base.encode64(bytes)}]}
    model = %LLMDB.Model{provider: :xai, id: "grok-imagine-image"}
    response = decode(ReqLLM.Providers.XAI.ImagesAPI, model, body)
    assert [%{data: ^bytes, media_type: "image/png"} = original] = Response.images(response)

    assert [%{data: ^bytes, media_type: "image/jpeg"}] = Response.generated_media(response)
    assert [^original] = response.message.content
    assert [^original] = List.last(response.context.messages).content
    assert [^original] = Response.images(response)
  end

  test "known image headers take precedence and unknown formats retain the supplied type" do
    png = <<137, "PNG", 13, 10, 26, 10>>
    webp = <<"RIFF", 4::little-32, "WEBP">>

    parts = [
      ContentPart.image(png, "image/jpeg"),
      ContentPart.image_url("data:image/png;base64," <> Base.encode64(webp)),
      ContentPart.image("GIF89a", "image/png"),
      ContentPart.image("opaque", "image/avif"),
      ContentPart.file(png, "original.bin", "application/octet-stream")
    ]

    assert Enum.map(Response.generated_media(response(parts)), & &1.media_type) ==
             ["image/png", "image/webp", "image/gif", "image/avif", "application/octet-stream"]
  end

  test "decodes inline data URIs and skips malformed siblings" do
    urls = ["data:image/png;base64,!", "data:image/jpeg;base64,AQI", @url]

    assert [%{type: :image, data: <<1, 2>>, media_type: "image/jpeg"}, %{url: @url}] =
             Response.generated_media(response(Enum.map(urls, &ContentPart.image_url/1)))
  end
end

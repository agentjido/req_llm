defmodule ReqLLM.Providers.XAI.ImagesAPITest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.XAI, async: true

  import ExUnit.CaptureLog

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.XAI
  alias ReqLLM.Providers.XAI.ImagesAPI

  defp stub_images(test_pid, response) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:image_request, conn.request_path, Jason.decode!(raw)})

      case response do
        {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
        body -> Req.Test.json(conn, body)
      end
    end)
  end

  defp generate(prompt, opts) do
    ReqLLM.generate_image(
      "xai:grok-imagine-image",
      prompt,
      [api_key: "xai-key", req_http_options: [plug: {Req.Test, __MODULE__}]] ++ opts
    )
  end

  test "requests URLs and keeps revised prompts while skipping unusable items" do
    stub_images(self(), %{
      "created" => 1,
      "data" => [
        %{"url" => "https://cdn.x.ai/1.png", "revised_prompt" => "A red square, studio light"},
        %{"url" => "https://cdn.x.ai/2.png"},
        %{"unexpected" => true}
      ]
    })

    assert {:ok, response} =
             generate("red square", response_format: :url, n: 2, aspect_ratio: "16:9")

    assert_received {:image_request, "/v1/images/generations", body}

    assert body == %{
             "model" => "grok-imagine-image",
             "prompt" => "red square",
             "n" => 2,
             "response_format" => "url",
             "aspect_ratio" => "16:9"
           }

    assert [
             %ContentPart{type: :image_url, url: "https://cdn.x.ai/1.png", metadata: meta},
             %ContentPart{type: :image_url, url: "https://cdn.x.ai/2.png", metadata: %{}}
           ] = response.message.content

    assert meta == %{revised_prompt: "A red square, studio light"}
    assert response.usage.image_usage.generated.count == 2
    assert response.provider_meta["xai"] == %{"created" => 1}
  end

  test "requests base64 images and defaults n to 1" do
    stub_images(self(), %{"data" => [%{"b64_json" => Base.encode64("png-bytes")}]})

    assert {:ok, response} = generate("blue circle", [])

    assert_received {:image_request, _path, body}
    assert body["response_format"] == "b64_json"
    assert body["n"] == 1
    refute Map.has_key?(body, "aspect_ratio")
    assert ReqLLM.Response.image_data(response) == "png-bytes"
  end

  test "warns about and omits explicitly requested options xAI does not support" do
    stub_images(self(), %{"data" => [%{"url" => "https://cdn.x.ai/3.png"}]})

    log =
      capture_log(fn ->
        assert {:ok, _response} = generate("green triangle", size: "1024x1024", quality: :hd)
      end)

    assert_received {:image_request, _path, body}
    refute Map.has_key?(body, "size")
    refute Map.has_key?(body, "quality")
    assert log =~ "size is not supported for xAI image generation and will be ignored"
    assert log =~ "quality is not supported for xAI image generation and will be ignored"
  end

  test "returns an API error for non-200 responses" do
    stub_images(self(), {400, %{"error" => "Prompt rejected"}})

    assert {:error, %ReqLLM.Error.API.Request{} = error} =
             generate("forbidden", max_retries: 0)

    assert %ReqLLM.Error.API.Response{
             reason: "xAI Images API error",
             status: 400,
             response_body: %{"error" => "Prompt rejected"}
           } = error.cause
  end

  test "takes the prompt from an explicit :context option" do
    context =
      Context.new([
        Context.user("first idea"),
        %Message{role: :assistant, content: [ContentPart.text("ok")]},
        Context.user("  final idea  ")
      ])

    {:ok, request} =
      XAI.prepare_request(:image, "xai:grok-imagine-image", "ignored prompt", context: context)

    assert request.options[:prompt] == "final idea"
    assert request.options[:context] == context
  end

  test "rejects contexts without a user prompt" do
    context = Context.new([Context.system("You draw pictures")])

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             XAI.prepare_request(:image, "xai:grok-imagine-image", context, [])

    assert parameter == "image generation requires a non-empty user text prompt"
  end

  test "image requests do not support streaming" do
    assert ImagesAPI.decode_stream_event(%{data: %{}}, nil) == []

    assert {:error,
            %ReqLLM.Error.Invalid.Parameter{parameter: "streaming not supported for :image"}} =
             ImagesAPI.attach_stream(nil, nil, [], ReqLLM.Finch)
  end
end

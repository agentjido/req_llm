defmodule ReqLLM.Providers.Google.CodecTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, StreamChunk}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google.{MessageEncoder, Options, RequestEncoder, ResponseBuilder}

  test "Imagen preserves role labels and converts image size and format" do
    context = Context.new([Context.system("Paint"), Context.user(""), Context.user("a tree")])

    for {format, mime} <- [
          {:webp, "image/webp"},
          {"image/jpeg", "image/jpeg"},
          {:other, "image/png"}
        ] do
      body =
        RequestEncoder.build_body(:image, "imagen-4.0-generate-001", context, %{
          size: {2048, 2048},
          output_format: format
        })

      assert body.instances == [%{prompt: "system: Paint\n\na tree"}]
      assert body.parameters == %{sampleImageSize: "2K", outputOptions: %{mimeType: mime}}
    end

    assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
      RequestEncoder.build_body(:image, "imagen-4.0-generate-001", nil, [])
    end

    assert %{contents: [_]} =
             RequestEncoder.build_body(:image, "gemini-2.5-flash-image", context, [])
  end

  test "Gemini accepts serialized system text, legacy parts and inline file bytes" do
    messages = [
      %{
        "role" => "system",
        "content" => [
          %{"type" => "text", "text" => "a"},
          %{type: :text, content: "b"},
          %{text: "c"}
        ]
      },
      %{"role" => "system", "content" => "d"},
      %{
        role: :user,
        content: [
          %{type: :text, content: "first"},
          %{"text" => "second"},
          "third",
          ContentPart.file("raw", "a.pdf", "application/pdf")
        ]
      }
    ]

    assert {%{parts: [%{text: "abc\n\nd"}]}, [%{parts: parts}]} =
             MessageEncoder.split_messages_for_gemini(messages, "gemini-2.5-flash")

    assert [
             %{text: "first"},
             %{text: "second"},
             %{text: "third"},
             %{inline_data: %{data: "cmF3"}}
           ] =
             parts
  end

  test "a map of provider options is validated with known string keys only" do
    options = %{
      "google_api" => "interactions",
      "unknown" => true,
      3 => false,
      google_thinking_level: :high
    }

    Options.validate_gemini_options!(:chat, "gemini-4-hydrogen", provider_options: options)

    assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
      Options.validate_gemini_options!(:chat, "gemini-4-hydrogen",
        provider_options: %{"temperature" => 0.1}
      )
    end
  end

  test "stream reductions keep text, signature and finish reason when rendered directly" do
    model = %LLMDB.Model{id: "gemini-2.5-flash", provider: :google}
    opts = [model: model, context: Context.new([Context.user("start")])]

    for meta <- [%{}, %{thought_signature: "sig"}] do
      chunks = [StreamChunk.text("ok", meta)]

      assert {:ok, reduction} =
               ReqLLM.Provider.Defaults.ResponseBuilder.reduce_output(
                 chunks,
                 %{finish_reason: :stop},
                 opts,
                 :stream
               )

      assert {:ok, resp} = ResponseBuilder.to_response(reduction, [])
      assert ReqLLM.Response.text(resp) == "ok"
      assert resp.finish_reason == :stop
      assert List.last(resp.context.messages) == resp.message
      if meta != %{}, do: assert(hd(resp.message.content).metadata[:thought_signature] == "sig")
    end
  end

  test "batch embeddings retain order, usage and a slot for missing values" do
    alias ReqLLM.Providers.Google.ResponseDecoder
    model = %LLMDB.Model{provider: :google, id: "text-embedding-004"}

    body = %{
      "embeddings" => [%{"values" => [1, 2]}, %{"embedding" => %{"values" => [3, 4]}}, %{}],
      "usageMetadata" => %{"totalTokenCount" => 3}
    }

    assert {:ok,
            %{
              "data" => [
                %{"index" => 0, "embedding" => [1, 2]},
                %{"index" => 1, "embedding" => [3, 4]},
                %{"index" => 2, "embedding" => []}
              ],
              "usageMetadata" => %{"totalTokenCount" => 3}
            }} = ResponseDecoder.decode_body(body, model, operation: :embedding)

    assert {:ok, %{"data" => []} = empty} =
             ResponseDecoder.decode_body(%{"embeddings" => []}, model, operation: :embedding)

    refute Map.has_key?(empty, "usageMetadata")
  end

  test "legacy Gemini schemas convert nested arrays and reject tuple items" do
    alias ReqLLM.Providers.Google.Schema

    props = %{
      "scores" => %{"type" => "array", "items" => %{"type" => "number"}},
      "ready" => %{"type" => "boolean"},
      "empty" => %{"type" => "null"}
    }

    source = %{"type" => "object", "properties" => props, "additionalProperties" => false}

    assert %{responseJsonSchema: ^source} =
             Schema.put_schema_for_model(%{}, "gemini-2.5-flash", %{schema: source})

    assert %{responseSchema: schema} =
             Schema.put_schema_for_model(%{}, "gemini-2.0-flash", %{schema: source})

    refute Map.has_key?(schema, "additionalProperties")
    assert schema["propertyOrdering"] == Map.keys(props)

    assert schema["properties"] == %{
             "scores" => %{"type" => "ARRAY", "items" => %{"type" => "NUMBER"}},
             "ready" => %{"type" => "BOOLEAN"},
             "empty" => %{"type" => "NULL"}
           }

    tuple = %{"type" => "array", "items" => [%{"type" => "string"}]}

    assert_raise ReqLLM.Error.Invalid.Parameter, ~r/tuple arrays/, fn ->
      Schema.put_schema_for_model(%{}, "gemini-2.0-flash", %{schema: tuple})
    end
  end

  test "mixed system text and video URLs retain their order and inferred types" do
    videos = [
      ContentPart.video_url("https://example.invalid/movie.mp4"),
      %{ContentPart.video_url("https://example.invalid/other.webm") | media_type: "video/webm"}
    ]

    context = Context.new([Context.user(videos)])
    model = "gemini-2.5-flash"
    user = MessageEncoder.encode_context_messages_for_gemini(context, model)
    system = %{role: :system, content: [%{"text" => "a"}, "b", 3]}

    assert {%{parts: [%{text: "ab3"}]}, [%{parts: parts}]} =
             MessageEncoder.split_messages_for_gemini([system | user], model)

    assert [%{fileData: %{mimeType: "video/mp4"}}, %{fileData: %{mimeType: "video/webm"}}] = parts
  end
end

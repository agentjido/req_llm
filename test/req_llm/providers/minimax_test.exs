defmodule ReqLLM.Providers.MinimaxTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Minimax, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Providers.Minimax
  alias ReqLLM.Providers.Minimax.ImagesAPI
  alias ReqLLM.StreamChunk
  alias ReqLLM.ToolCall

  test "media body options preserve false and read nested flags only when needed" do
    opts = %{
      prompt_optimizer: false,
      provider_options: %{prompt_optimizer: true, fast_pretreatment: false},
      response_format: "custom",
      aspect_ratio: 42
    }

    image = ImagesAPI.build_body(:image, "model", "prompt", opts)
    assert image["prompt_optimizer"] == false
    assert image["response_format"] == "custom"
    refute Map.has_key?(image, "aspect_ratio")
    video = Minimax.VideoAPIV1.build_body(:video, "model", [], opts)
    assert video["fast_pretreatment"] == false
    assert video["prompt_optimizer"] == false
  end

  test "MiniMax media HTTP failures preserve retry hints and operation error precedence" do
    req = Request.new(private: %{operation: :video})

    resp =
      ReqLLM.HTTP.Response.new(
        status: 429,
        headers: [{"retry-after", "5"}, {"private", "x"}],
        body: %{}
      )

    for {api, label} <- [
          {ImagesAPI, "Images"},
          {Minimax.VideoAPI, "Video"},
          {Minimax.VideoAPIV1, "Video"}
        ] do
      assert {:error, error} = api.decode_response(req, resp)
      assert error.status == 429
      assert error.headers == [{"retry-after", "5"}]
      assert error.reason == "MiniMax #{label} API error"

      failed = %{
        resp
        | body: %{"base_resp" => %{"status_code" => 9, "status_msg" => "bad input"}}
      }

      assert {:error, error} = api.decode_response(req, failed)
      assert error.reason == "MiniMax error 9: bad input"
      expected = if api == Minimax.VideoAPIV1, do: 429, else: 9
      assert error.status == expected
    end
  end

  defp minimax_model(model_id \\ "MiniMax-M2.7") do
    %LLMDB.Model{
      id: model_id,
      model: model_id,
      provider_model_id: model_id,
      provider: :minimax,
      name: model_id,
      family: "minimax-m2",
      capabilities: %{chat: true, tools: %{enabled: true}},
      limits: %{context: 204_800, output: 2048},
      extra: %{wire: %{protocol: "openai_chat"}}
    }
  end

  defp minimax_m3_1_model do
    %LLMDB.Model{
      id: "MiniMax-M3.1-Flash",
      model: "MiniMax-M3.1-Flash",
      provider_model_id: "MiniMax-M3.1-Flash",
      provider: :minimax,
      name: "MiniMax-M3.1-Flash",
      family: "minimax",
      capabilities: %{
        chat: true,
        tools: %{enabled: true},
        reasoning: %{
          enabled: true,
          effort: %{
            supported: true,
            values: ["low", "medium", "high", "xhigh", "max"],
            default: "max"
          },
          thinking: %{supported: true, types: ["adaptive"], disable_supported: false}
        }
      },
      limits: %{context: 1_000_000, output: 524_288},
      extra: %{wire: %{protocol: "openai_chat"}}
    }
  end

  defp minimax_image_model(model_id \\ "image-01") do
    %LLMDB.Model{
      id: model_id,
      model: model_id,
      provider_model_id: model_id,
      provider: :minimax,
      name: model_id,
      family: "minimax-image",
      capabilities: %{images: true},
      limits: %{},
      extra: %{}
    }
  end

  describe "provider contract" do
    test "provider schema exposes MiniMax-specific request fields" do
      schema_keys = Minimax.provider_schema().schema |> Keyword.keys()

      assert :max_completion_tokens in schema_keys
      assert :reasoning_split in schema_keys
      assert :thinking in schema_keys
      assert :prompt_optimizer in schema_keys
      assert :subject_reference in schema_keys
    end
  end

  test "exposes chat application failures returned inside HTTP 200" do
    body = %{
      "choices" => nil,
      "base_resp" => %{"status_code" => 1004, "status_msg" => "authentication failed"}
    }

    for encoded <- [body, Jason.encode!(body)] do
      assert {:error,
              %ReqLLM.Error.API.Request{
                status: 200,
                provider_code: "1004",
                reason: "authentication failed"
              }} =
               Minimax.decode_response(http_request(), http_response(200, encoded))
    end
  end

  describe "model fallback" do
    test "resolves native MiniMax model strings even before LLMDB catalog support" do
      assert {:ok, model} = ReqLLM.model("minimax:MiniMax-M2.7")
      assert model.provider == :minimax
      assert model.id == "MiniMax-M2.7"
      assert model.capabilities.chat == true
      assert model.limits.context == 204_800
    end
  end

  describe "request preparation" do
    test "prepare_request caps a metadata-derived token limit at the recommended value" do
      {:ok, request} =
        Minimax.prepare_request(:chat, minimax_m3_1_model(), "Hello world", [])

      assert decoded_request_body(request)["max_completion_tokens"] == 131_072
    end

    test "prepare_request preserves an explicit token limit at the model output budget" do
      {:ok, request} =
        Minimax.prepare_request(:chat, minimax_m3_1_model(), "Hello world", max_tokens: 524_288)

      assert decoded_request_body(request)["max_completion_tokens"] == 524_288
    end

    test "prepare_request caps the object-generation token default" do
      {:ok, compiled_schema} =
        ReqLLM.Schema.compile(answer: [type: :string, required: true])

      {:ok, request} =
        Minimax.prepare_request(:object, minimax_m3_1_model(), "Return an answer",
          compiled_schema: compiled_schema
        )

      assert decoded_request_body(request)["max_completion_tokens"] == 131_072
    end

    test "prepare_request rejects embedding operations" do
      {:error, error} = Minimax.prepare_request(:embedding, minimax_model(), "Hello", [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error
    end
  end

  describe "option translation and body encoding" do
    test "translate_options maps max_tokens and removes ignored fields" do
      {translated, warnings} =
        Minimax.translate_options(
          :chat,
          minimax_model(),
          max_tokens: 256,
          presence_penalty: 0.1,
          frequency_penalty: 0.2,
          seed: 123,
          reasoning_effort: :high,
          reasoning_token_budget: 1000
        )

      assert translated[:max_completion_tokens] == 256
      refute Keyword.has_key?(translated, :max_tokens)
      refute Keyword.has_key?(translated, :presence_penalty)
      refute Keyword.has_key?(translated, :frequency_penalty)
      refute Keyword.has_key?(translated, :seed)
      refute Keyword.has_key?(translated, :reasoning_effort)
      refute Keyword.has_key?(translated, :reasoning_token_budget)
      assert length(warnings) == 5
      refute Enum.any?(warnings, &String.contains?(&1, "max_completion_tokens"))
    end

    test "translate_options preserves an explicit token limit up to the model output budget" do
      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_m3_1_model(), max_tokens: 524_288)

      assert translated[:max_completion_tokens] == 524_288
      assert warnings == []

      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_m3_1_model(), max_tokens: 200_000)

      assert translated[:max_completion_tokens] == 200_000
      assert warnings == []
    end

    test "translate_options forwards every MiniMax-M3.1-Flash thinking level" do
      for effort <- [:low, :medium, :high, :xhigh, :max] do
        {translated, warnings} =
          Minimax.translate_options(:chat, minimax_m3_1_model(), reasoning_effort: effort)

        assert translated[:reasoning_effort] == effort
        assert warnings == []
      end

      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_m3_1_model(), reasoning_effort: "xhigh")

      assert translated[:reasoning_effort] == :xhigh
      assert warnings == []
    end

    test "translate_options reads thinking levels from catalog metadata" do
      model = ReqLLM.model!("minimax:MiniMax-M3.1-Flash")

      {translated, warnings} = Minimax.translate_options(:chat, model, reasoning_effort: :xhigh)

      assert translated[:reasoning_effort] == :xhigh
      assert warnings == []
    end

    test "translate_options raises unsupported thinking levels to :low on MiniMax-M3.1-Flash" do
      for effort <- [:none, :minimal] do
        {translated, warnings} =
          Minimax.translate_options(:chat, minimax_m3_1_model(), reasoning_effort: effort)

        assert translated[:reasoning_effort] == :low
        assert Enum.any?(warnings, &(&1 =~ "was raised to :low"))
      end
    end

    test "translate_options omits the default thinking level" do
      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_m3_1_model(), reasoning_effort: :default)

      refute Keyword.has_key?(translated, :reasoning_effort)
      assert warnings == []
    end

    test "translate_options is idempotent for reasoning controls" do
      {first, []} =
        Minimax.translate_options(:chat, minimax_m3_1_model(),
          reasoning_effort: :xhigh,
          thinking: %{type: "adaptive"}
        )

      {second, warnings} = Minimax.translate_options(:chat, minimax_m3_1_model(), first)

      assert second[:reasoning_effort] == :xhigh
      assert second[:thinking] == %{type: "adaptive"}
      assert warnings == []
    end

    test "translate_options drops thinking levels for models that ignore them" do
      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_model("MiniMax-M3"), reasoning_effort: :xhigh)

      refute Keyword.has_key?(translated, :reasoning_effort)
      assert Enum.any?(warnings, &(&1 =~ "does not tune thinking depth"))
    end

    test "translate_options keeps thinking disabled only where MiniMax allows it" do
      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_m3_1_model(), thinking: %{type: "disabled"})

      refute Keyword.has_key?(translated, :thinking)
      assert Enum.any?(warnings, &(&1 =~ "always thinks"))

      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_model("MiniMax-M3"),
          thinking: %{type: "disabled"}
        )

      assert translated[:thinking] == %{type: "disabled"}
      assert warnings == []
    end

    test "translate_options forces reasoning_split on MiniMax-M3.1-Flash" do
      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_m3_1_model(), reasoning_split: false)

      assert translated[:reasoning_split] == true
      assert Enum.any?(warnings, &(&1 =~ "requires reasoning_split: true"))

      {translated, warnings} =
        Minimax.translate_options(:chat, minimax_model(), reasoning_split: false)

      assert translated[:reasoning_split] == false
      assert warnings == []
    end

    test "build_body emits MiniMax-compatible chat body" do
      body =
        Minimax.build_body(:chat, minimax_model(), context_fixture(),
          stream: false,
          max_tokens: 256,
          max_completion_tokens: 256,
          reasoning_split: true
        )

      decoded = decoded_request_body(body)

      assert decoded["model"] == "MiniMax-M2.7"
      assert decoded["max_completion_tokens"] == 256
      assert decoded["reasoning_split"] == true
      refute Map.has_key?(decoded, "max_tokens")
      assert is_list(decoded["messages"])
    end

    test "build_body can disable reasoning_split explicitly" do
      body =
        Minimax.build_body(:chat, minimax_model(), context_fixture(),
          stream: false,
          reasoning_split: false
        )

      decoded = decoded_request_body(body)

      assert decoded["reasoning_split"] == false
    end

    test "build_body forwards reasoning_effort and thinking" do
      decoded =
        Minimax.build_body(:chat, minimax_m3_1_model(), context_fixture(),
          stream: false,
          reasoning_effort: :xhigh,
          thinking: %{type: "adaptive"}
        )
        |> decoded_request_body()

      assert decoded["reasoning_effort"] == "xhigh"
      assert decoded["thinking"] == %{"type" => "adaptive"}
      assert decoded["reasoning_split"] == true
    end

    test "build_body reads reasoning controls passed through provider_options" do
      decoded =
        Minimax.build_body(:chat, minimax_m3_1_model(), context_fixture(),
          stream: false,
          provider_options: [reasoning_effort: "max"]
        )
        |> decoded_request_body()

      assert decoded["reasoning_effort"] == "max"
    end

    test "build_body converts normalized MiniMax reasoning_details back to provider wire shape" do
      reasoning_details = [
        %ReasoningDetails{
          text: "I should call the tool.\n",
          signature: "reasoning-text-1",
          encrypted?: false,
          provider: :minimax,
          format: "MiniMax-response-v1",
          index: 0,
          provider_data: %{"type" => "reasoning.text"}
        }
      ]

      context =
        Context.new([
          Context.user("Use the add tool."),
          Context.assistant("",
            tool_calls: [ToolCall.new("call_1", "add", ~s({"a":2,"b":3}))]
          )
          |> Map.put(:reasoning_details, reasoning_details)
        ])

      body =
        Minimax.build_body(:chat, minimax_model(), context,
          stream: false,
          reasoning_split: true
        )

      decoded = decoded_request_body(body)
      assistant = Enum.at(decoded["messages"], 1)

      assert [
               %{
                 "type" => "reasoning.text",
                 "id" => "reasoning-text-1",
                 "format" => "MiniMax-response-v1",
                 "index" => 0,
                 "text" => "I should call the tool.\n"
               }
             ] = assistant["reasoning_details"]

      refute Map.has_key?(hd(assistant["reasoning_details"]), "signature")
      refute Map.has_key?(hd(assistant["reasoning_details"]), "provider")
      refute Map.has_key?(hd(assistant["reasoning_details"]), "provider_data")
      refute Map.has_key?(hd(assistant["reasoning_details"]), "encrypted?")
    end
  end

  describe "response decoding" do
    test "decode_response preserves reasoning_details on message and context" do
      reasoning_details = [%{"type" => "reasoning.text", "text" => "Thinking"}]

      body =
        openai_format_json_fixture(model: "MiniMax-M2.7", content: "Final answer")
        |> put_in(["choices", Access.at(0), "message", "reasoning_details"], reasoning_details)

      mock_resp = http_response(200, body)

      mock_req =
        http_request(
          private: %{
            context: context_fixture(),
            model: minimax_model(),
            operation: :chat
          }
        )

      assert {:ok, response} = Minimax.decode_response(mock_req, mock_resp)

      assert [%ReqLLM.Message.ReasoningDetails{} = detail] = response.message.reasoning_details

      assert detail.text == "Thinking"
      assert detail.provider == :minimax
      assert detail.format == "minimax-response-v1"
      assert detail.index == 0
      assert detail.provider_data == %{"type" => "reasoning.text"}
      assert List.last(response.context.messages).reasoning_details == [detail]
    end
  end

  describe "streaming support" do
    test "prepare_request builds translated streaming request" do
      {:ok, request} =
        Minimax.prepare_request(:chat, minimax_model(), context_fixture(),
          api_key: "test-key-12345",
          max_tokens: 128,
          presence_penalty: 0.1,
          stream: true
        )

      assert %Request{} = request
      assert request.method == :post
      assert String.contains?(Request.build_uri(request).path, "/chat/completions")
      assert request_header(request, "authorization") == "Bearer test-key-12345"
      assert request_header(request, "accept") == "text/event-stream"

      decoded = decoded_request_body(request)
      assert decoded["stream"] == true
      assert decoded["reasoning_split"] == true
      assert decoded["max_completion_tokens"] == 128
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "presence_penalty")
    end

    test "prepare_request streaming caps metadata-derived token limit at recommended value" do
      {:ok, request} =
        Minimax.prepare_request(:chat, minimax_m3_1_model(), context_fixture(),
          api_key: "test-key-12345",
          stream: true
        )

      decoded = decoded_request_body(request)
      assert decoded["max_completion_tokens"] == 131_072
    end

    test "prepare_request streaming preserves explicit token limit at model output budget" do
      {:ok, request} =
        Minimax.prepare_request(:chat, minimax_m3_1_model(), context_fixture(),
          api_key: "test-key-12345",
          max_tokens: 524_288,
          stream: true
        )

      decoded = decoded_request_body(request)
      assert decoded["max_completion_tokens"] == 524_288
    end

    test "stream response builder assembles MiniMax reasoning fragments" do
      model = minimax_model("MiniMax-M2.7")
      context = Context.new([Context.user("Think briefly.")])

      chunks = [
        StreamChunk.meta(%{
          reasoning_details: [
            %ReasoningDetails{
              text: "First ",
              signature: "reasoning-text-1",
              encrypted?: false,
              provider: :minimax,
              format: "MiniMax-response-v1",
              index: 0,
              provider_data: %{"type" => "reasoning.text"}
            }
          ]
        }),
        StreamChunk.meta(%{
          reasoning_details: [
            %ReasoningDetails{
              text: "second.",
              signature: "reasoning-text-1",
              encrypted?: false,
              provider: :minimax,
              format: "MiniMax-response-v1",
              index: 0,
              provider_data: %{"type" => "reasoning.text"}
            }
          ]
        }),
        StreamChunk.text("Done")
      ]

      builder = ResponseBuilder.for_model(model)

      assert ReqLLM.Providers.Minimax.ResponseBuilder = builder

      assert {:ok, response} =
               builder.build_response(chunks, %{finish_reason: :stop},
                 context: context,
                 model: model
               )

      assert [
               %ReasoningDetails{
                 text: "First second.",
                 signature: "reasoning-text-1",
                 provider: :minimax,
                 format: "MiniMax-response-v1",
                 index: 0,
                 provider_data: %{"type" => "reasoning.text"}
               }
             ] = response.message.reasoning_details

      assert List.last(response.context.messages).reasoning_details ==
               response.message.reasoning_details
    end

    test "stream decoding matches non-streaming reasoning details" do
      reasoning_detail = %{
        "type" => "reasoning.text",
        "id" => "reasoning-text-1",
        "format" => "MiniMax-response-v1",
        "index" => 0,
        "text" => "Think"
      }

      event = %{
        data: %{
          "choices" => [
            %{
              "index" => 0,
              "delta" => %{
                "reasoning_content" => "Think",
                "reasoning_details" => [reasoning_detail]
              }
            }
          ]
        }
      }

      assert [%StreamChunk{type: :thinking}, %StreamChunk{type: :meta} = metadata_chunk] =
               Minimax.decode_stream_event(event, minimax_model())

      body =
        openai_format_json_fixture(model: "MiniMax-M2.7", content: "Done")
        |> put_in(
          ["choices", Access.at(0), "message", "reasoning_details"],
          [reasoning_detail]
        )

      request =
        http_request(
          private: %{
            context: context_fixture(),
            model: minimax_model(),
            operation: :chat
          }
        )

      assert {:ok, response} = Minimax.decode_response(request, http_response(200, body))

      assert metadata_chunk.metadata.reasoning_details == response.message.reasoning_details

      assert [
               %ReasoningDetails{
                 text: "Think",
                 signature: "reasoning-text-1",
                 provider: :minimax,
                 format: "MiniMax-response-v1",
                 index: 0,
                 provider_data: %{"type" => "reasoning.text"}
               }
             ] = metadata_chunk.metadata.reasoning_details
    end
  end

  describe "image generation" do
    test "prepare_request for :image creates /image_generation request with api_mod" do
      model = minimax_image_model()

      {:ok, request} = Minimax.prepare_request(:image, model, "A red square", api_key: "test-key")

      assert %Request{} = request
      assert request.url == "/image_generation"
      assert request.method == :post
      assert request.base_url == "https://api.minimax.io/v1"
      assert request.private[:api_mod] == ImagesAPI
      assert request.private[:prompt] == "A red square"
      assert request.private[:operation] == :image
    end

    test "prepare_request for :image rejects empty prompt" do
      model = minimax_image_model()
      context = Context.new([Context.system("you are helpful")])

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Minimax.prepare_request(:image, model, context, api_key: "test-key")
    end

    test "build_body emits MiniMax-native JSON with base64 response format" do
      body =
        ImagesAPI.build_body(:image, minimax_image_model(), "A lighthouse",
          n: 2,
          aspect_ratio: "16:9",
          response_format: :binary,
          seed: 42,
          provider_options: [prompt_optimizer: true]
        )

      assert body["model"] == "image-01"
      assert body["prompt"] == "A lighthouse"
      assert body["n"] == 2
      assert body["aspect_ratio"] == "16:9"
      assert body["response_format"] == "base64"
      assert body["seed"] == 42
      assert body["prompt_optimizer"] == true
      refute Map.has_key?(body, "subject_reference")
    end

    test "build_body maps size to aspect_ratio when aspect_ratio is absent" do
      body =
        ImagesAPI.build_body(:image, minimax_image_model(), "A lighthouse",
          size: "1024x1024",
          response_format: :url
        )

      assert body["aspect_ratio"] == "1:1"
      assert body["response_format"] == "url"
      refute Map.has_key?(body, "width")
      refute Map.has_key?(body, "height")
    end

    test "build_body preserves string and tuple non-canonical sizes" do
      for size <- ["1792x1024", {1792, 1024}] do
        body =
          ImagesAPI.build_body(:image, minimax_image_model(), "A lighthouse",
            size: size,
            response_format: :url
          )

        assert body["width"] == 1792
        assert body["height"] == 1024
        refute Map.has_key?(body, "aspect_ratio")
      end
    end

    test "build_body forwards subject_reference for image-to-image" do
      body =
        ImagesAPI.build_body(:image, minimax_image_model(), "A girl by a window",
          response_format: :binary,
          provider_options: [
            subject_reference: [type: "character", image_file: "https://example.com/face.jpg"]
          ]
        )

      assert body["subject_reference"] == [
               %{"type" => "character", "image_file" => "https://example.com/face.jpg"}
             ]
    end

    test "prepare_request accepts a string-keyed subject_reference map" do
      model = minimax_image_model()

      {:ok, request} =
        Minimax.prepare_request(:image, model, "A girl by a window",
          api_key: "test-key",
          provider_options: [
            subject_reference: %{
              "type" => "character",
              "image_file" => "https://example.com/face.jpg"
            }
          ]
        )

      body = decoded_request_body(request)

      assert body["subject_reference"] == [
               %{"type" => "character", "image_file" => "https://example.com/face.jpg"}
             ]
    end

    test "generate_image completes a MiniMax public API round trip" do
      image_data = <<0xFF, 0xD8, 0xFF, 0xE0, "generated-image">>

      HTTPTest.stub(__MODULE__, fn req ->
        assert req.method == :post
        assert Request.build_uri(req).path == "/v1/image_generation"
        assert Request.get_header(req, "authorization") == "Bearer test-key"

        request_json = Jason.decode!(IO.iodata_to_binary(req.body))

        assert request_json["model"] == "image-01"
        assert request_json["prompt"] == "A girl by a window"
        assert request_json["width"] == 1792
        assert request_json["height"] == 1024

        assert request_json["subject_reference"] == [
                 %{
                   "type" => "character",
                   "image_file" => "https://example.com/face.jpg"
                 }
               ]

        HTTPTest.json(%{
          "id" => "trace-public-api",
          "data" => %{"image_base64" => [Base.encode64(image_data)]},
          "base_resp" => %{"status_code" => 0, "status_msg" => "success"}
        })
      end)

      assert {:ok, response} =
               ReqLLM.generate_image(minimax_image_model(), "A girl by a window",
                 api_key: "test-key",
                 size: "1792x1024",
                 provider_options: [
                   subject_reference: %{
                     "type" => "character",
                     "image_file" => "https://example.com/face.jpg"
                   }
                 ],
                 http_options: [adapter: {HTTPTest, __MODULE__}]
               )

      assert response.id == "trace-public-api"
      assert ReqLLM.Response.image_data(response) == image_data
      assert [%{type: :image, media_type: "image/jpeg"}] = ReqLLM.Response.images(response)
    end

    test "decode_response detects image media type from decoded bytes" do
      req =
        http_request(
          url: ImagesAPI.path(),
          private: %{model: minimax_image_model(), context: %Context{messages: []}},
          options: [output_format: :png]
        )

      images = [
        {<<0xFF, 0xD8, 0xFF, 0xE0, "jpeg">>, "image/jpeg"},
        {<<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, "png">>, "image/png"},
        {<<"RIFF", 4::little-32, "WEBP", "webp">>, "image/webp"}
      ]

      for {image_data, expected_media_type} <- images do
        resp =
          http_response(200, %{
            "id" => "trace-123",
            "data" => %{"image_base64" => [Base.encode64(image_data)]},
            "base_resp" => %{"status_code" => 0, "status_msg" => "success"}
          })

        assert {:ok, %ReqLLM.Response{} = response} = ImagesAPI.decode_response(req, resp)
        assert response.id == "trace-123"
        assert ReqLLM.Response.image_data(response) == image_data

        [part] = ReqLLM.Response.images(response)
        assert part.type == :image
        assert part.media_type == expected_media_type
      end
    end

    test "decode_response decodes image_urls array into image_url content parts" do
      req =
        http_request(
          url: ImagesAPI.path(),
          private: %{model: minimax_image_model(), context: %Context{messages: []}}
        )

      resp =
        http_response(200, %{
          "data" => %{"image_urls" => ["https://example.com/img1.png"]}
        })

      assert {:ok, %ReqLLM.Response{} = response} = ImagesAPI.decode_response(req, resp)
      assert ReqLLM.Response.image_url(response) == "https://example.com/img1.png"

      [part] = ReqLLM.Response.images(response)
      assert part.type == :image_url
    end

    test "decode_response returns an error on base_resp status_code != 0 even with HTTP 200" do
      req =
        http_request(
          url: ImagesAPI.path(),
          private: %{model: minimax_image_model(), context: %Context{messages: []}}
        )

      resp =
        http_response(200, %{
          "data" => %{},
          "base_resp" => %{"status_code" => 1026, "status_msg" => "Sensitive content"}
        })

      assert {:error, %ReqLLM.Error.API.Response{} = result} =
               ImagesAPI.decode_response(req, resp)

      assert result.status == 1026
      assert result.reason =~ "1026"
    end
  end

  test "replayed reasoning maps use wire keys and omit absent fields" do
    details = [
      %{provider: :minimax, signature: "s", provider_data: %{extra: 1}},
      %{"provider" => "minimax", "index" => 1, "text" => "next", "provider_data" => nil},
      %{"type" => "custom"}
    ]

    assistant = Map.put(Context.assistant("answer"), :reasoning_details, details)
    context = Context.new([Context.user("question"), assistant])

    body =
      Minimax.build_body(:chat, minimax_model(), context, stream: false, reasoning_split: true)

    message = List.last(decoded_request_body(body)["messages"])

    assert message["reasoning_details"] == [
             %{
               "type" => "reasoning.text",
               "index" => 0,
               "id" => "s",
               "extra" => 1,
               "format" => "minimax-response-v1"
             },
             %{
               "type" => "reasoning.text",
               "index" => 1,
               "text" => "next",
               "format" => "minimax-response-v1"
             },
             %{"type" => "custom"}
           ]
  end
end

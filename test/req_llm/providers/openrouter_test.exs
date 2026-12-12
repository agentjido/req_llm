defmodule ReqLLM.Providers.OpenRouterTest do
  @moduledoc """
  Provider-level tests for OpenRouter implementation.

  Tests the provider contract directly without going through Generation layer.
  Focus: prepare_request -> build_body -> decode_response pipeline.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenRouter, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenRouter
  alias ReqLLM.StreamChunk

  describe "request preparation & pipeline wiring" do
    test "prepare_request uses JSON payload for transcription" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4o-mini-transcribe")

      {:ok, request} =
        OpenRouter.prepare_request(:transcription, model, "audio-bytes",
          language: "en",
          media_type: "audio/wav",
          provider_options: [
            openrouter_provider: %{order: ["OpenAI"], require_parameters: true},
            temperature: 0.1
          ]
        )

      body = decoded_request_body(request)

      assert request.url == "/audio/transcriptions"
      assert Request.build_uri(request).path == "/api/v1/audio/transcriptions"
      assert request.method == :post
      assert request_header(request, "content-type") == "application/json"
      refute request.options[:form_multipart]
      assert body["model"] == "openai/gpt-4o-mini-transcribe"
      assert body["input_audio"]["data"] == Base.encode64("audio-bytes")
      assert body["input_audio"]["format"] == "wav"
      assert body["language"] == "en"
      assert body["temperature"] == 0.1

      assert body["provider"] == %{
               "order" => ["OpenAI"],
               "require_parameters" => true
             }
    end

    test "error handling for invalid configurations" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      {:error, error} = OpenRouter.prepare_request(:unsupported, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      {:ok, wrong_model} = ReqLLM.model("xai:grok-3")

      assert {:error, %ReqLLM.Error.Invalid.Provider{}} =
               OpenRouter.prepare_request(:chat, wrong_model, context, [])
    end
  end

  describe "body encoding & context translation" do
    test "build_body strips tool_choice auto from request body" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "test_tool",
          description: "A test tool",
          parameter_schema: [
            name: [type: :string, required: true, doc: "A name parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      for auto <- [:auto, "auto"] do
        body =
          OpenRouter.build_body(:chat, model, context,
            stream: false,
            tools: [tool],
            tool_choice: auto
          )

        decoded = decoded_request_body(body)

        assert is_list(decoded["tools"])

        refute Map.has_key?(decoded, "tool_choice"),
               "tool_choice #{inspect(auto)} should be stripped from request body"
      end
    end

    test "build_body with streaming includes stream_options without duplicates" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      body = OpenRouter.build_body(:chat, model, context, stream: true)
      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["stream"] == true
      assert decoded["stream_options"] == %{"include_usage" => true}
    end

    test "build_body with openrouter_usage option" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          openrouter_usage: %{include: true}
        )

      decoded = decoded_request_body(body)

      assert decoded["usage"] == %{"include" => true}
    end

    test "build_body with openrouter_plugins option" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          openrouter_plugins: [%{id: "web"}]
        )

      decoded = decoded_request_body(body)

      assert decoded["plugins"] == [%{"id" => "web"}]
    end

    test "build_body with multiple openrouter_plugins" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          openrouter_plugins: [%{id: "web"}, %{id: "code"}]
        )

      decoded = decoded_request_body(body)

      assert decoded["plugins"] == [%{"id" => "web"}, %{"id" => "code"}]
    end

    test "build_body with openrouter_safety_settings option" do
      {:ok, model} = ReqLLM.model("openrouter:google/gemini-2.5-flash")
      context = context_fixture()

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          openrouter_safety_settings: [
            %{category: "HARM_CATEGORY_HARASSMENT", threshold: "OFF"},
            %{category: "HARM_CATEGORY_HATE_SPEECH", threshold: "BLOCK_ONLY_HIGH"}
          ]
        )

      decoded = decoded_request_body(body)

      assert decoded["safety_settings"] == [
               %{"category" => "HARM_CATEGORY_HARASSMENT", "threshold" => "OFF"},
               %{"category" => "HARM_CATEGORY_HATE_SPEECH", "threshold" => "BLOCK_ONLY_HIGH"}
             ]
    end

    test "build_body omits safety_settings when openrouter_safety_settings is absent" do
      {:ok, model} = ReqLLM.model("openrouter:google/gemini-2.5-flash")
      context = context_fixture()

      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)

      refute Map.has_key?(decoded, "safety_settings")
    end

    test "build_body with file-parser plugin encodes PDF files in OpenRouter format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      pdf_data = "%PDF test"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "document.pdf", "application/pdf")
          ])
        ])

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          openrouter_plugins: [%{id: "file-parser", pdf: %{engine: "mistral-ocr"}}]
        )

      decoded = decoded_request_body(body)

      [message] = decoded["messages"]
      [text_part, file_part] = message["content"]

      assert text_part == %{"type" => "text", "text" => "Summarize this PDF"}

      assert file_part == %{
               "type" => "file",
               "file" => %{
                 "filename" => "document.pdf",
                 "file_data" => "data:application/pdf;base64,#{Base.encode64(pdf_data)}"
               }
             }
    end

    test "build_body without file-parser encodes PDF files in OpenRouter format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      pdf_data = "%PDF test"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "document.pdf", "application/pdf")
          ])
        ])

      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)

      [message] = decoded["messages"]
      [_, file_part] = message["content"]

      assert file_part == %{
               "type" => "file",
               "file" => %{
                 "filename" => "document.pdf",
                 "file_data" => "data:application/pdf;base64,#{Base.encode64(pdf_data)}"
               }
             }
    end

    test "build_body preserves mixed content while encoding PDF files" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      pdf_data = "%PDF mixed"
      text_file_data = "plain text"

      context =
        Context.new([
          Context.user([
            ContentPart.image_url("https://example.com/chart.png", %{
              detail: "high",
              cache_control: %{type: "ephemeral"}
            }),
            ContentPart.file_id("file-existing"),
            ContentPart.file(text_file_data, "notes.txt", "text/plain"),
            ContentPart.file(pdf_data, "document.pdf", "application/pdf")
          ])
        ])

      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)

      [message] = decoded["messages"]
      [image_part, file_reference, text_file_part, pdf_part] = message["content"]

      assert image_part == %{
               "type" => "image_url",
               "image_url" => %{
                 "url" => "https://example.com/chart.png",
                 "detail" => "high"
               },
               "cache_control" => %{"type" => "ephemeral"}
             }

      assert file_reference == %{
               "type" => "file",
               "file" => %{"file_id" => "file-existing"}
             }

      assert text_file_part == %{
               "type" => "image_url",
               "image_url" => %{
                 "url" => "data:text/plain;base64,#{Base.encode64(text_file_data)}"
               }
             }

      assert pdf_part == %{
               "type" => "file",
               "file" => %{
                 "filename" => "document.pdf",
                 "file_data" => "data:application/pdf;base64,#{Base.encode64(pdf_data)}"
               }
             }
    end

    test "build_body preserves thinking content while encoding PDF files" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      pdf_data = "%PDF reasoning"

      context =
        Context.new([
          Context.assistant([
            ContentPart.thinking("Reason about the document"),
            ContentPart.text("Document summary"),
            ContentPart.file(pdf_data, "document.pdf", "application/pdf")
          ])
        ])

      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)

      [message] = decoded["messages"]
      [text_part, pdf_part] = message["content"]

      assert message["reasoning_content"] == "Reason about the document"
      assert text_part == %{"type" => "text", "text" => "Document summary"}
      assert pdf_part["type"] == "file"
      assert pdf_part["file"]["filename"] == "document.pdf"
    end

    test "build_body rejects video content in messages that contain PDF files" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")

      context =
        Context.new([
          Context.user([
            ContentPart.file("%PDF video", "document.pdf", "application/pdf"),
            ContentPart.video_url("https://example.com/video.mp4")
          ])
        ])

      assert_raise ReqLLM.Error.Invalid.Message,
                   ~r/Video URLs are not supported/,
                   fn ->
                     OpenRouter.build_body(:chat, model, context, stream: false)
                   end
    end

    test "build_body encodes mp3 file parts as OpenRouter input_audio" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      audio_data = "audio bytes"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Transcribe this audio"),
            ContentPart.file(audio_data, "speech.mp3", "audio/mpeg")
          ])
        ])

      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded = decoded_request_body(body)

      [message] = decoded["messages"]
      [text_part, audio_part] = message["content"]

      assert text_part == %{"type" => "text", "text" => "Transcribe this audio"}

      assert audio_part == %{
               "type" => "input_audio",
               "input_audio" => %{
                 "data" => Base.encode64(audio_data),
                 "format" => "mp3"
               }
             }

      refute Map.has_key?(audio_part, "image_url")
    end

    test "build_body rejects unsupported audio file formats" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")

      context =
        Context.new([
          Context.user([
            ContentPart.file("audio bytes", "speech.ogg", "audio/ogg")
          ])
        ])

      assert_raise ReqLLM.Error.Invalid.Message,
                   ~r/OpenRouter chat audio input supports only mp3 and wav/,
                   fn ->
                     OpenRouter.build_body(:chat, model, context, stream: false)
                   end
    end

    test "prepare_request streaming with file-parser plugin encodes PDF files" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")
      pdf_data = "%PDF stream"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "stream.pdf", "application/pdf")
          ])
        ])

      opts = [
        stream: true,
        openrouter_plugins: [%{id: "file-parser", pdf: %{engine: "mistral-ocr"}}]
      ]

      {:ok, request} = OpenRouter.prepare_request(:chat, model, context, opts)

      decoded = decoded_request_body(request)
      [message] = decoded["messages"]
      [_, file_part] = message["content"]

      assert decoded["stream"] == true

      assert decoded["plugins"] == [
               %{"id" => "file-parser", "pdf" => %{"engine" => "mistral-ocr"}}
             ]

      assert file_part == %{
               "type" => "file",
               "file" => %{
                 "filename" => "stream.pdf",
                 "file_data" => "data:application/pdf;base64,#{Base.encode64(pdf_data)}"
               }
             }
    end

    test "prepare_request streaming without file-parser encodes PDF files" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")
      pdf_data = "%PDF stream"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "stream.pdf", "application/pdf")
          ])
        ])

      {:ok, request} = OpenRouter.prepare_request(:chat, model, context, stream: true)

      decoded = decoded_request_body(request)
      [message] = decoded["messages"]
      [_, file_part] = message["content"]

      assert decoded["stream"] == true
      refute Map.has_key?(decoded, "plugins")

      assert file_part == %{
               "type" => "file",
               "file" => %{
                 "filename" => "stream.pdf",
                 "file_data" => "data:application/pdf;base64,#{Base.encode64(pdf_data)}"
               }
             }
    end

    test "prepare_request streaming encodes wav file parts as OpenRouter input_audio" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")
      audio_data = "wav bytes"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Describe the audio"),
            ContentPart.file(audio_data, "clip.wav", "audio/wav")
          ])
        ])

      {:ok, request} = OpenRouter.prepare_request(:chat, model, context, stream: true)

      decoded = decoded_request_body(request)
      [message] = decoded["messages"]
      [_, audio_part] = message["content"]

      assert decoded["stream"] == true

      assert audio_part == %{
               "type" => "input_audio",
               "input_audio" => %{
                 "data" => Base.encode64(audio_data),
                 "format" => "wav"
               }
             }
    end

    test "prepare_request streaming rejects unsupported audio file formats" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")

      context =
        Context.new([
          Context.user([
            ContentPart.file("audio bytes", "speech.ogg", "audio/ogg")
          ])
        ])

      assert {:error, %ReqLLM.Error.Invalid.Message{} = error} =
               OpenRouter.prepare_request(:chat, model, context, stream: true)

      assert Exception.message(error) =~ "OpenRouter chat audio input supports only mp3 and wav"
    end

    test "build_body with response_format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      response_format = %{type: "json_object"}

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          response_format: response_format
        )

      decoded = decoded_request_body(body)

      assert decoded["response_format"] == %{"type" => "json_object"}
    end

    test "build_body enforces strict requirements for raw JSON schema response_format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      response_format = %{
        "type" => "json_schema",
        "json_schema" => %{
          "name" => "response",
          "strict" => true,
          "schema" => %{
            "type" => "object",
            "properties" => %{
              "receipt" => %{
                "anyOf" => [
                  %{
                    "type" => "object",
                    "properties" => %{
                      "items" => %{
                        "type" => "array",
                        "items" => %{
                          "type" => "object",
                          "properties" => %{"item_name" => %{"type" => "string"}}
                        }
                      }
                    }
                  },
                  %{"type" => "null"}
                ]
              },
              "error" => %{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]}
            }
          }
        }
      }

      body =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          response_format: response_format
        )

      schema = decoded_request_body(body)["response_format"]["json_schema"]["schema"]

      assert Enum.sort(schema["required"]) == ["error", "receipt"]
      assert schema["additionalProperties"] == false

      [receipt_object, %{"type" => "null"}] = schema["properties"]["receipt"]["anyOf"]
      assert receipt_object["required"] == ["items"]
      assert receipt_object["additionalProperties"] == false

      item_schema = receipt_object["properties"]["items"]["items"]
      assert item_schema["required"] == ["item_name"]
      assert item_schema["additionalProperties"] == false
    end

    test "build_body OpenRouter-specific options" do
      {:ok, model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")
      context = context_fixture()

      test_cases = [
        {[openrouter_models: ["anthropic/claude-3-haiku", "openai/gpt-4"]],
         fn json -> assert json["models"] == ["anthropic/claude-3-haiku", "openai/gpt-4"] end},
        {[openrouter_route: "fallback"], fn json -> assert json["route"] == "fallback" end},
        {[openrouter_provider: %{require_parameters: true}],
         fn json -> assert json["provider"] == %{"require_parameters" => true} end},
        {[openrouter_transforms: ["middle-out"]],
         fn json -> assert json["transforms"] == ["middle-out"] end},
        {[openrouter_top_k: 40], fn json -> assert json["top_k"] == 40 end},
        {[openrouter_repetition_penalty: 1.1],
         fn json -> assert json["repetition_penalty"] == 1.1 end},
        {[openrouter_min_p: 0.05], fn json -> assert json["min_p"] == 0.05 end},
        {[openrouter_top_a: 0.2], fn json -> assert json["top_a"] == 0.2 end},
        {[openrouter_top_logprobs: 5], fn json -> assert json["top_logprobs"] == 5 end},
        {[openrouter_session_id: "req-llm-test-session"],
         fn json -> assert json["session_id"] == "req-llm-test-session" end},
        {[openrouter_prompt_cache_key: "req-llm-test-cache-key"],
         fn json -> assert json["prompt_cache_key"] == "req-llm-test-cache-key" end},
        {[], fn json -> refute Map.has_key?(json, "prompt_cache_key") end}
      ]

      for {opts, assertion} <- test_cases do
        body = OpenRouter.build_body(:chat, model, context, [stream: false] ++ opts)
        decoded = decoded_request_body(body)
        assertion.(decoded)
      end
    end
  end

  describe "response decoding" do
    test "decode_response normalizes nested url_citation annotations" do
      response_body = %{
        "id" => "gen-citations",
        "model" => "perplexity/sonar",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{
              "role" => "assistant",
              "content" => "Hello world is a traditional first program.",
              "annotations" => [
                %{
                  "type" => "url_citation",
                  "url_citation" => %{
                    "url" => "https://en.wikipedia.org/wiki/Hello,_world",
                    "title" => "Hello, world - Wikipedia",
                    "start_index" => 0,
                    "end_index" => 0
                  }
                },
                %{
                  "type" => "url_citation",
                  "url_citation" => %{
                    "url" => "https://press.rebus.community/programmingfundamentals/",
                    "title" => "Programming Fundamentals",
                    "start_index" => 0,
                    "end_index" => 0
                  }
                }
              ]
            },
            "finish_reason" => "stop"
          }
        ]
      }

      {:ok, model} = ReqLLM.model("openrouter:perplexity/sonar")

      mock_req =
        http_request(private: %{req_llm_model: model, context: context_fixture(), stream: false})

      assert {:ok, response} =
               OpenRouter.decode_response(mock_req, http_response(200, response_body))

      expected = [
        %{
          "type" => "url_citation",
          "url" => "https://en.wikipedia.org/wiki/Hello,_world",
          "title" => "Hello, world - Wikipedia",
          "start_index" => 0,
          "end_index" => 0
        },
        %{
          "type" => "url_citation",
          "url" => "https://press.rebus.community/programmingfundamentals/",
          "title" => "Programming Fundamentals",
          "start_index" => 0,
          "end_index" => 0
        }
      ]

      assert response.provider_meta["annotations"] == expected
      assert ReqLLM.Response.annotations(response) == expected
    end

    test "prepare_request :object with :json_schema mode uses native schema" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [
        compiled_schema: schema,
        provider_options: [openrouter_structured_output_mode: :json_schema]
      ]

      {:ok, request} = OpenRouter.prepare_request(:object, model, context, opts)
      decoded = decoded_request_body(request)

      assert %{
               "type" => "json_schema",
               "json_schema" => %{
                 "strict" => true,
                 "name" => "structured_output",
                 "schema" => _
               }
             } = decoded["response_format"]

      refute Map.has_key?(decoded, "tools")
      refute Map.has_key?(decoded, "tool_choice")
      assert decoded["max_tokens"] == model.limits.output
    end

    test "prepare_request for :object with json_schema mode respects custom max_tokens" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [
        compiled_schema: schema,
        max_tokens: 8192,
        provider_options: [openrouter_structured_output_mode: :json_schema]
      ]

      {:ok, request} = OpenRouter.prepare_request(:object, model, context, opts)

      assert decoded_request_body(request)["max_tokens"] == 8192
    end

    test "prepare_request for :object with json_schema mode enforces minimum max_tokens" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [
        compiled_schema: schema,
        max_tokens: 50,
        provider_options: [openrouter_structured_output_mode: :json_schema]
      ]

      {:ok, request} = OpenRouter.prepare_request(:object, model, context, opts)

      assert decoded_request_body(request)["max_tokens"] == 200
    end

    test "prepare_request for :object falls back to tools when mode is not :json_schema" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [compiled_schema: schema]

      {:ok, request} = OpenRouter.prepare_request(:object, model, context, opts)
      decoded = decoded_request_body(request)

      assert is_list(decoded["tools"])

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "structured_output"}
             }

      refute Map.has_key?(decoded, "response_format")
      assert decoded["max_tokens"] == model.limits.output
    end

    test "decode_stream_event handles streaming chunks" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")

      events = [
        %{data: %{"choices" => [%{"delta" => %{"content" => "Hello"}}]}},
        %{data: %{"choices" => [%{"delta" => %{"content" => " world"}}]}},
        %{data: %{"choices" => [%{"finish_reason" => "stop"}]}},
        %{data: "[DONE]"}
      ]

      chunks = Enum.flat_map(events, &OpenRouter.decode_stream_event(&1, model))

      assert [
               %StreamChunk{type: :content, text: "Hello"},
               %StreamChunk{type: :content, text: " world"},
               %StreamChunk{type: :meta, metadata: %{finish_reason: :stop}},
               %StreamChunk{type: :meta, metadata: %{terminal?: true}}
             ] = chunks
    end
  end

  describe "option translation" do
    test "provider implements translate_options/3" do
      assert function_exported?(OpenRouter, :translate_options, 3)
    end

    test "translate_options validates openrouter_top_k with OpenAI models" do
      {:ok, openai_model} = ReqLLM.model("openrouter:openai/gpt-4")

      opts = [temperature: 0.7, openrouter_top_k: 40]
      {translated_opts, warnings} = OpenRouter.translate_options(:chat, openai_model, opts)

      refute Keyword.has_key?(translated_opts, :openrouter_top_k)
      assert length(warnings) == 1
      assert hd(warnings) =~ "openrouter_top_k is not available for OpenAI models"
    end

    test "translate_options allows openrouter_top_k for non-OpenAI models" do
      {:ok, anthropic_model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")

      opts = [temperature: 0.7, openrouter_top_k: 40]
      {translated_opts, warnings} = OpenRouter.translate_options(:chat, anthropic_model, opts)

      assert Keyword.get(translated_opts, :openrouter_top_k) == 40
      assert warnings == []
    end

    test "translate_options handles legacy parameter names with warnings" do
      {:ok, model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")

      opts = [
        temperature: 0.7,
        models: ["anthropic/claude-3-haiku", "openai/gpt-4"],
        route: "fallback",
        top_k: 40
      ]

      {translated_opts, warnings} = OpenRouter.translate_options(:chat, model, opts)

      assert Keyword.get(translated_opts, :openrouter_models) == [
               "anthropic/claude-3-haiku",
               "openai/gpt-4"
             ]

      assert Keyword.get(translated_opts, :openrouter_route) == "fallback"
      assert Keyword.get(translated_opts, :openrouter_top_k) == 40

      refute Keyword.has_key?(translated_opts, :models)
      refute Keyword.has_key?(translated_opts, :route)
      refute Keyword.has_key?(translated_opts, :top_k)

      assert length(warnings) == 3
      warning_text = Enum.join(warnings, " ")
      assert warning_text =~ "models is deprecated"
      assert warning_text =~ "route is deprecated"
      assert warning_text =~ "top_k is deprecated"
    end

    test "provider-specific option handling" do
      schema_keys = OpenRouter.provider_schema().schema |> Keyword.keys()
      supported_opts = OpenRouter.supported_provider_options()

      for provider_option <- schema_keys do
        assert provider_option in supported_opts,
               "Expected #{provider_option} to be in supported options"
      end
    end
  end

  describe "object generation edge cases" do
    test "prepare_request creates configured embedding request" do
      model =
        LLMDB.Model.new!(%{
          provider: :openrouter,
          id: "openai/text-embedding-3-small",
          capabilities: %{embeddings: true}
        })

      opts = [
        dimensions: 16,
        encoding_format: "float",
        provider_options: [input_type: "search_query"]
      ]

      {:ok, request} = OpenRouter.prepare_request(:embedding, model, "Hello", opts)
      body = decoded_request_body(request)

      assert request.url == "/embeddings"
      assert request.method == :post
      assert request.private[:operation] == :embedding
      assert body["model"] == "openai/text-embedding-3-small"
      assert body["input"] == "Hello"
      assert body["dimensions"] == 16
      assert body["encoding_format"] == "float"
      assert body["input_type"] == "search_query"
    end

    test "build_body includes OpenRouter embedding options" do
      model = %LLMDB.Model{provider: :openrouter, id: "openai/text-embedding-3-small"}

      body =
        OpenRouter.build_body(:embedding, model, "Hello",
          dimensions: 16,
          encoding_format: "float",
          input_type: "search_query",
          openrouter_provider: %{order: ["openai"]},
          user: "test-user"
        )

      decoded = decoded_request_body(body)

      assert decoded["model"] == "openai/text-embedding-3-small"
      assert decoded["input"] == "Hello"
      assert decoded["dimensions"] == 16
      assert decoded["encoding_format"] == "float"
      assert decoded["input_type"] == "search_query"
      assert decoded["provider"] == %{"order" => ["openai"]}
      assert decoded["user"] == "test-user"
    end
  end

  describe "error handling & robustness" do
  end

  describe "OpenRouter-specific features" do
    test "model routing parameters are encoded correctly" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      routing_opts = [
        openrouter_models: ["openai/gpt-4", "anthropic/claude-3-haiku"],
        openrouter_route: "fallback",
        openrouter_provider: %{require_parameters: true}
      ]

      body = OpenRouter.build_body(:chat, model, context, routing_opts)
      decoded = decoded_request_body(body)

      assert decoded["models"] == ["openai/gpt-4", "anthropic/claude-3-haiku"]
      assert decoded["route"] == "fallback"
      assert decoded["provider"] == %{"require_parameters" => true}
    end

    test "transform parameters are encoded correctly" do
      {:ok, model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")
      context = context_fixture()

      transforms = ["middle-out", "prompt-simplify"]

      body = OpenRouter.build_body(:chat, model, context, openrouter_transforms: transforms)
      decoded = decoded_request_body(body)

      assert decoded["transforms"] == transforms
    end

    test "sampling parameters are encoded correctly" do
      {:ok, model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")
      context = context_fixture()

      sampling_opts = [
        openrouter_top_k: 40,
        openrouter_repetition_penalty: 1.05,
        openrouter_min_p: 0.05,
        openrouter_top_a: 0.2,
        openrouter_top_logprobs: 3
      ]

      body = OpenRouter.build_body(:chat, model, context, sampling_opts)
      decoded = decoded_request_body(body)

      assert decoded["top_k"] == 40
      assert decoded["repetition_penalty"] == 1.05
      assert decoded["min_p"] == 0.05
      assert decoded["top_a"] == 0.2
      assert decoded["top_logprobs"] == 3
    end

    test "app attribution headers are added correctly" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")

      opts = [
        temperature: 0.7,
        app_referer: "https://myapp.com",
        app_title: "My Cool App"
      ]

      {:ok, request} = OpenRouter.prepare_request(:chat, model, "Hello", opts)

      assert request_header(request, "http-referer") == "https://myapp.com"
      assert request_header(request, "x-title") == "My Cool App"
    end
  end

  describe "reasoning_details support" do
    test "extracts reasoning_details as ReasoningDetails structs from non-streaming response" do
      fixture_path =
        Path.join([
          __DIR__,
          "..",
          "..",
          "support",
          "fixtures",
          "openrouter",
          "google_gemini_2_5_flash",
          "reasoning_basic.json"
        ])

      fixture = File.read!(fixture_path) |> Jason.decode!()

      req = http_request()
      resp = http_response(200, fixture["response"]["body"])

      assert {:ok, response} = OpenRouter.decode_response(req, resp)

      assert response.message.reasoning_details != nil
      assert is_list(response.message.reasoning_details)
      refute Enum.empty?(response.message.reasoning_details)

      [first_detail | _] = response.message.reasoning_details
      assert %ReqLLM.Message.ReasoningDetails{} = first_detail
      assert first_detail.provider == :openrouter
      assert first_detail.format == "unknown"
      assert first_detail.provider_data == %{"type" => "reasoning.text"}
      assert is_binary(first_detail.text)
      assert String.contains?(first_detail.text, "Recalling Multiplication")
    end

    test "reasoning_details is nil for non-reasoning responses" do
      req = http_request()

      resp =
        http_response(200, %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => "Hello world"
              },
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{
            "prompt_tokens" => 10,
            "completion_tokens" => 2,
            "total_tokens" => 12
          }
        })

      assert {:ok, response} = OpenRouter.decode_response(req, resp)
      assert response.message.reasoning_details == nil
    end

    test "encodes ReasoningDetails structs in subsequent requests" do
      message_with_reasoning = %ReqLLM.Message{
        role: :assistant,
        content: [
          ReqLLM.Message.ContentPart.text("The answer is 84")
        ],
        reasoning_details: [
          %ReqLLM.Message.ReasoningDetails{
            text: "Let me break down 12 * 7...",
            provider: :openrouter,
            format: "google-gemini-v1",
            index: 0,
            provider_data: %{"type" => "reasoning.text"}
          }
        ]
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          },
          message_with_reasoning,
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("Now multiply by 2")]
          }
        ]
      }

      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-2.5-flash"}
      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded_body = decoded_request_body(body)

      messages = decoded_body["messages"]
      assistant_message = Enum.find(messages, fn msg -> msg["role"] == "assistant" end)

      assert assistant_message != nil
      assert assistant_message["reasoning_details"] != nil
      assert is_list(assistant_message["reasoning_details"])
      assert length(assistant_message["reasoning_details"]) == 1

      [detail] = assistant_message["reasoning_details"]
      assert detail["type"] == "reasoning.text"
      assert detail["format"] == "google-gemini-v1"
      assert detail["text"] == "Let me break down 12 * 7..."
    end

    test "sends no message metadata for a tool result built from a map" do
      context =
        Context.new([
          Context.user("Find the patient"),
          %ReqLLM.Message{
            role: :assistant,
            content: [],
            tool_calls: [
              %ReqLLM.ToolCall{
                id: "call_1",
                type: "function",
                function: %{name: "identify_patient", arguments: ~s({"name":"Ana"})}
              }
            ],
            reasoning_details: [
              %ReqLLM.Message.ReasoningDetails{
                text: "I should look the patient up.",
                provider: :openrouter,
                format: "unknown",
                index: 0,
                provider_data: %{"type" => "reasoning.text"}
              }
            ]
          },
          Context.tool_result("call_1", "identify_patient", %{found: false, patients: []})
        ])

      model = %LLMDB.Model{provider: :openrouter, id: "z-ai/glm-4.6"}

      decoded =
        OpenRouter.build_body(:chat, model, context,
          stream: false,
          openrouter_provider: %{only: ["z-ai"], allow_fallbacks: false}
        )
        |> decoded_request_body()

      refute Enum.any?(decoded["messages"], &Map.has_key?(&1, "metadata"))

      [_user, assistant_message, tool_message] = decoded["messages"]

      assert [%{"text" => "I should look the patient up."}] =
               assistant_message["reasoning_details"]

      assert %{"role" => "tool", "tool_call_id" => "call_1", "name" => "identify_patient"} =
               tool_message

      assert Jason.decode!(tool_message["content"]) == %{"found" => false, "patients" => []}
    end

    test "reasoning_details preserved in full round-trip" do
      fixture_path =
        Path.join([
          __DIR__,
          "..",
          "..",
          "support",
          "fixtures",
          "openrouter",
          "google_gemini_2_5_flash",
          "reasoning_basic.json"
        ])

      fixture = File.read!(fixture_path) |> Jason.decode!()

      req = http_request()
      resp = http_response(200, fixture["response"]["body"])

      assert {:ok, first_response} = OpenRouter.decode_response(req, resp)

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          },
          first_response.message,
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("Double it")]
          }
        ]
      }

      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-2.5-flash"}
      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded_body = decoded_request_body(body)

      messages = decoded_body["messages"]
      assistant_message = Enum.find(messages, fn msg -> msg["role"] == "assistant" end)

      assert assistant_message["reasoning_details"] != nil

      original_details =
        fixture["response"]["body"]["choices"]
        |> List.first()
        |> get_in(["message", "reasoning_details"])

      [encoded_detail] = assistant_message["reasoning_details"]
      [original_detail] = original_details

      assert encoded_detail["type"] == original_detail["type"]
      assert encoded_detail["format"] == original_detail["format"]
      assert encoded_detail["index"] == original_detail["index"]
      assert encoded_detail["text"] == original_detail["text"]
    end

    test "empty reasoning_details array not encoded (cleaner wire format)" do
      message = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text("Hello")],
        reasoning_details: []
      }

      context = %ReqLLM.Context{messages: [message]}
      model = %LLMDB.Model{provider: :openrouter, id: "openai/gpt-4"}

      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded_body = decoded_request_body(body)

      assistant_message = List.first(decoded_body["messages"])
      refute Map.has_key?(assistant_message, "reasoning_details")
    end

    test "reasoning_details validation rejects malformed data" do
      req = http_request()

      resp =
        http_response(200, %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => "Answer",
                "reasoning_details" => ["not", "maps"]
              },
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
        })

      assert {:ok, response} = OpenRouter.decode_response(req, resp)
      assert response.message.reasoning_details == nil
    end

    test "reasoning_details attached to last context message, not duplicated" do
      fixture_path =
        Path.join([
          __DIR__,
          "..",
          "..",
          "support",
          "fixtures",
          "openrouter",
          "google_gemini_2_5_flash",
          "reasoning_basic.json"
        ])

      fixture = File.read!(fixture_path) |> Jason.decode!()

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          }
        ]
      }

      req =
        http_request(
          private: %{context: context},
          options: [model: "google/gemini-2.5-flash", stream: false]
        )

      resp = http_response(200, fixture["response"]["body"])

      assert {:ok, response} = OpenRouter.decode_response(req, resp)

      assert %ReqLLM.Message{reasoning_details: details} = response.message
      assert is_list(details) and details != []

      assert %ReqLLM.Context{messages: msgs} = response.context
      assert length(msgs) == 2

      [user_msg, assistant_msg] = msgs
      assert user_msg.role == :user
      assert assistant_msg.role == :assistant
      assert assistant_msg.reasoning_details == details
    end

    test "skips non-OpenRouter reasoning details with warning during encoding" do
      import ExUnit.CaptureLog

      message_with_foreign_reasoning = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text("The answer is 84")],
        reasoning_details: [
          %ReqLLM.Message.ReasoningDetails{
            text: "Anthropic thinking content",
            provider: :anthropic,
            format: "anthropic-thinking-v1",
            index: 0,
            provider_data: %{"type" => "thinking"}
          }
        ]
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("What is 12*7?")]
          },
          message_with_foreign_reasoning
        ]
      }

      model = %LLMDB.Model{provider: :openrouter, id: "openai/gpt-4"}

      log =
        capture_log(fn ->
          body = OpenRouter.build_body(:chat, model, context, stream: false)
          decoded_body = decoded_request_body(body)

          assistant_message =
            Enum.find(decoded_body["messages"], fn msg -> msg["role"] == "assistant" end)

          refute Map.has_key?(assistant_message, "reasoning_details")
        end)

      assert log =~ "Skipping non-OpenRouter reasoning detail from provider:"
      assert log =~ "anthropic"
    end

    test "encodes ReasoningDetails with signature and provider data fields" do
      message_with_signature = %ReqLLM.Message{
        role: :assistant,
        content: [ReqLLM.Message.ContentPart.text("The answer")],
        reasoning_details: [
          %ReqLLM.Message.ReasoningDetails{
            text: "Reasoning text",
            signature: "encrypted-sig-token",
            encrypted?: true,
            provider: :openrouter,
            format: "google-gemini-v1",
            index: 0,
            provider_data: %{"type" => "reasoning.text", "id" => "rs_123"}
          }
        ]
      }

      context = %ReqLLM.Context{
        messages: [
          %ReqLLM.Message{
            role: :user,
            content: [ReqLLM.Message.ContentPart.text("Question")]
          },
          message_with_signature
        ]
      }

      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-2.5-flash"}
      body = OpenRouter.build_body(:chat, model, context, stream: false)
      decoded_body = decoded_request_body(body)

      assistant_message =
        Enum.find(decoded_body["messages"], fn msg -> msg["role"] == "assistant" end)

      [detail] = assistant_message["reasoning_details"]
      assert detail["id"] == "rs_123"
      assert detail["signature"] == "encrypted-sig-token"
      assert detail["signature_encrypted"] == true
      assert detail["text"] == "Reasoning text"
    end
  end
end

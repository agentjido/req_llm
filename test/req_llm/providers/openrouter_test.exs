defmodule ReqLLM.Providers.OpenRouterTest do
  @moduledoc """
  Provider-level tests for OpenRouter implementation.

  Tests the provider contract directly without going through Generation layer.
  Focus: prepare_request -> attach -> request -> decode pipeline.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenRouter, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenRouter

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

      body = ReqLLM.Test.Helpers.json_body(request)

      assert request.url.path == "/audio/transcriptions"
      assert request.method == :post
      assert Req.Request.get_header(request, "content-type") == ["application/json"]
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

      # Unsupported operation
      {:error, error} = OpenRouter.prepare_request(:unsupported, model, context, [])
      assert %ReqLLM.Error.Invalid.Parameter{} = error

      # Provider mismatch
      {:ok, wrong_model} = ReqLLM.model("xai:grok-3")

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        Req.new() |> OpenRouter.attach(wrong_model, [])
      end
    end
  end

  describe "body encoding & context translation" do
    test "encode_body strips tool_choice auto from request body" do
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
        mock_request = %Req.Request{
          options: [
            context: context,
            model: model.model,
            stream: false,
            tools: [tool],
            tool_choice: auto
          ]
        }

        updated_request = OpenRouter.encode_body(mock_request)
        decoded = ReqLLM.Test.Helpers.json_body(updated_request)

        assert is_list(decoded["tools"])

        refute Map.has_key?(decoded, "tool_choice"),
               "tool_choice #{inspect(auto)} should be stripped from request body"
      end
    end

    test "encode_body with streaming includes stream_options without duplicates" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: true
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(updated_request))
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["stream"] == true
      assert decoded["stream_options"] == %{"include_usage" => true}
    end

    test "encode_body with openrouter_usage option" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          openrouter_usage: %{include: true}
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["usage"] == %{"include" => true}
    end

    test "encode_body with openrouter_plugins option" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          openrouter_plugins: [%{id: "web"}]
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["plugins"] == [%{"id" => "web"}]
    end

    test "encode_body with multiple openrouter_plugins" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          openrouter_plugins: [%{id: "web"}, %{id: "code"}]
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["plugins"] == [%{"id" => "web"}, %{"id" => "code"}]
    end

    test "encode_body with openrouter_safety_settings option" do
      {:ok, model} = ReqLLM.model("openrouter:google/gemini-2.5-flash")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          openrouter_safety_settings: [
            %{category: "HARM_CATEGORY_HARASSMENT", threshold: "OFF"},
            %{category: "HARM_CATEGORY_HATE_SPEECH", threshold: "BLOCK_ONLY_HIGH"}
          ]
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["safety_settings"] == [
               %{"category" => "HARM_CATEGORY_HARASSMENT", "threshold" => "OFF"},
               %{"category" => "HARM_CATEGORY_HATE_SPEECH", "threshold" => "BLOCK_ONLY_HIGH"}
             ]
    end

    test "encode_body omits safety_settings when openrouter_safety_settings is absent" do
      {:ok, model} = ReqLLM.model("openrouter:google/gemini-2.5-flash")
      context = context_fixture()

      mock_request = %Req.Request{
        options: [context: context, model: model.model, stream: false]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      refute Map.has_key?(decoded, "safety_settings")
    end

    test "encode_body with file-parser plugin encodes PDF files in OpenRouter format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      pdf_data = "%PDF test"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "document.pdf", "application/pdf")
          ])
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          openrouter_plugins: [%{id: "file-parser", pdf: %{engine: "mistral-ocr"}}]
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

    test "encode_body without file-parser encodes PDF files in OpenRouter format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      pdf_data = "%PDF test"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "document.pdf", "application/pdf")
          ])
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

    test "encode_body preserves mixed content while encoding PDF files" do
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

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

    test "encode_body preserves thinking content while encoding PDF files" do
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

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      [message] = decoded["messages"]
      [text_part, pdf_part] = message["content"]

      assert message["reasoning_content"] == "Reason about the document"
      assert text_part == %{"type" => "text", "text" => "Document summary"}
      assert pdf_part["type"] == "file"
      assert pdf_part["file"]["filename"] == "document.pdf"
    end

    test "encode_body rejects video content in messages that contain PDF files" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")

      context =
        Context.new([
          Context.user([
            ContentPart.file("%PDF video", "document.pdf", "application/pdf"),
            ContentPart.video_url("https://example.com/video.mp4")
          ])
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      assert_raise ReqLLM.Error.Invalid.Message,
                   ~r/Video URLs are not supported/,
                   fn ->
                     OpenRouter.encode_body(mock_request)
                   end
    end

    test "encode_body encodes mp3 file parts as OpenRouter input_audio" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      audio_data = "audio bytes"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Transcribe this audio"),
            ContentPart.file(audio_data, "speech.mp3", "audio/mpeg")
          ])
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

    test "encode_body rejects unsupported audio file formats" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")

      context =
        Context.new([
          Context.user([
            ContentPart.file("audio bytes", "speech.ogg", "audio/ogg")
          ])
        ])

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false
        ]
      }

      assert_raise ReqLLM.Error.Invalid.Message,
                   ~r/OpenRouter chat audio input supports only mp3 and wav/,
                   fn ->
                     OpenRouter.encode_body(mock_request)
                   end
    end

    test "attach_stream with file-parser plugin encodes PDF files in OpenRouter format" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")
      pdf_data = "%PDF stream"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "stream.pdf", "application/pdf")
          ])
        ])

      opts = [openrouter_plugins: [%{id: "file-parser", pdf: %{engine: "mistral-ocr"}}]]

      {:ok, finch_request} = OpenRouter.attach_stream(model, context, opts, MyApp.Finch)

      decoded = Jason.decode!(finch_request.body)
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

    test "attach_stream without file-parser encodes PDF files in OpenRouter format" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")
      pdf_data = "%PDF stream"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Summarize this PDF"),
            ContentPart.file(pdf_data, "stream.pdf", "application/pdf")
          ])
        ])

      {:ok, finch_request} = OpenRouter.attach_stream(model, context, [], MyApp.Finch)

      decoded = Jason.decode!(finch_request.body)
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

    test "attach_stream encodes wav file parts as OpenRouter input_audio" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")
      audio_data = "wav bytes"

      context =
        Context.new([
          Context.user([
            ContentPart.text("Describe the audio"),
            ContentPart.file(audio_data, "clip.wav", "audio/wav")
          ])
        ])

      {:ok, finch_request} = OpenRouter.attach_stream(model, context, [], MyApp.Finch)

      decoded = Jason.decode!(finch_request.body)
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

    test "attach_stream rejects unsupported audio file formats" do
      model = ReqLLM.model!("openrouter:openai/gpt-4")

      context =
        Context.new([
          Context.user([
            ContentPart.file("audio bytes", "speech.ogg", "audio/ogg")
          ])
        ])

      assert {:error, %ReqLLM.Error.Invalid.Message{} = error} =
               OpenRouter.attach_stream(model, context, [], MyApp.Finch)

      assert Exception.message(error) =~ "OpenRouter chat audio input supports only mp3 and wav"
    end

    test "encode_body with response_format" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()

      response_format = %{type: "json_object"}

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          response_format: response_format
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["response_format"] == %{"type" => "json_object"}
    end

    test "encode_body enforces strict requirements for raw JSON schema response_format" do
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

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          response_format: response_format
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)

      schema =
        ReqLLM.Test.Helpers.json_body(updated_request)["response_format"]["json_schema"]["schema"]

      assert Enum.sort(schema["required"]) == ["error", "receipt"]
      assert schema["additionalProperties"] == false

      [receipt_object, %{"type" => "null"}] = schema["properties"]["receipt"]["anyOf"]
      assert receipt_object["required"] == ["items"]
      assert receipt_object["additionalProperties"] == false

      item_schema = receipt_object["properties"]["items"]["items"]
      assert item_schema["required"] == ["item_name"]
      assert item_schema["additionalProperties"] == false
    end

    test "encode_body OpenRouter-specific options" do
      {:ok, model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")
      context = context_fixture()

      test_cases = [
        # OpenRouter routing options
        {[openrouter_models: ["anthropic/claude-3-haiku", "openai/gpt-4"]],
         fn json -> assert json["models"] == ["anthropic/claude-3-haiku", "openai/gpt-4"] end},
        {[openrouter_route: "fallback"], fn json -> assert json["route"] == "fallback" end},
        {[openrouter_provider: %{require_parameters: true}],
         fn json -> assert json["provider"] == %{"require_parameters" => true} end},
        {[openrouter_transforms: ["middle-out"]],
         fn json -> assert json["transforms"] == ["middle-out"] end},
        # Sampling parameters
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
        mock_request = %Req.Request{
          options: [context: context, model: model.model, stream: false] ++ opts
        }

        updated_request = OpenRouter.encode_body(mock_request)
        decoded = ReqLLM.Test.Helpers.json_body(updated_request)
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

      mock_req = %Req.Request{
        options: [context: context_fixture(), stream: false],
        private: %{req_llm_model: model}
      }

      {_req, resp} =
        OpenRouter.decode_response({mock_req, %Req.Response{status: 200, body: response_body}})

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

      assert resp.body.provider_meta["annotations"] == expected
      assert ReqLLM.Response.annotations(resp.body) == expected
    end

    test "prepare_request for :object with openrouter_structured_output_mode: :json_schema uses native schema" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [
        compiled_schema: schema,
        provider_options: [openrouter_structured_output_mode: :json_schema]
      ]

      {:ok, request} = OpenRouter.prepare_request(:object, model, context, opts)

      assert %{
               type: "json_schema",
               json_schema: %{
                 strict: true,
                 name: "structured_output",
                 schema: _
               }
             } = request.options[:response_format]

      refute Map.has_key?(request.options, :tools)
      refute Map.has_key?(request.options, :tool_choice)
      assert request.options[:max_tokens] == model.limits.output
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

      assert request.options[:max_tokens] == 8192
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

      assert request.options[:max_tokens] == 200
    end

    test "prepare_request for :object falls back to tools when mode is not :json_schema" do
      {:ok, model} = ReqLLM.model("openrouter:openai/gpt-4")
      context = context_fixture()
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string])

      opts = [compiled_schema: schema]

      {:ok, request} = OpenRouter.prepare_request(:object, model, context, opts)

      assert Map.has_key?(request.options, :tools)

      assert request.options[:tool_choice] == %{
               type: "function",
               function: %{name: "structured_output"}
             }

      refute Map.has_key?(request.options, :response_format)
      assert request.options[:max_tokens] == model.limits.output
    end

    test "decode_response handles streaming responses" do
      # Create mock streaming chunks
      stream_chunks = [
        %{"choices" => [%{"delta" => %{"content" => "Hello"}}]},
        %{"choices" => [%{"delta" => %{"content" => " world"}}]},
        %{"choices" => [%{"finish_reason" => "stop"}]}
      ]

      # Create a mock stream
      mock_stream = Stream.map(stream_chunks, & &1)

      # Create a mock Req response with streaming body
      mock_resp = %Req.Response{
        status: 200,
        body: mock_stream
      }

      # Create a mock request with context and model
      context = context_fixture()
      model = "openai/gpt-4"

      mock_req = %Req.Request{
        options: [context: context, stream: true, model: model]
      }

      # Test decode_response directly
      {req, resp} = OpenRouter.decode_response({mock_req, mock_resp})

      assert req == mock_req
      assert %ReqLLM.Response{} = resp.body

      response = resp.body
      assert response.stream? == true
      assert is_struct(response.stream, Stream)
      assert response.model == model

      # Verify context is preserved (original messages only in streaming)
      assert length(response.context.messages) == 2

      # Verify stream structure and processing
      assert response.usage == %{
               input_tokens: 0,
               output_tokens: 0,
               total_tokens: 0,
               cached_tokens: 0,
               reasoning_tokens: 0
             }

      assert response.finish_reason == nil
      assert response.provider_meta == %{}
    end
  end

  describe "option translation" do
    test "provider implements translate_options/3" do
      # OpenRouter implements translate_options/3 for various alias handling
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

      # Legacy parameters should be converted
      assert Keyword.get(translated_opts, :openrouter_models) == [
               "anthropic/claude-3-haiku",
               "openai/gpt-4"
             ]

      assert Keyword.get(translated_opts, :openrouter_route) == "fallback"
      assert Keyword.get(translated_opts, :openrouter_top_k) == 40

      # Original parameters should be removed
      refute Keyword.has_key?(translated_opts, :models)
      refute Keyword.has_key?(translated_opts, :route)
      refute Keyword.has_key?(translated_opts, :top_k)

      # Should generate warnings
      assert length(warnings) == 3
      warning_text = Enum.join(warnings, " ")
      assert warning_text =~ "models is deprecated"
      assert warning_text =~ "route is deprecated"
      assert warning_text =~ "top_k is deprecated"
    end

    test "provider-specific option handling" do
      # Test that provider-specific options are present in the provider schema
      schema_keys = OpenRouter.provider_schema().schema |> Keyword.keys()

      # Test that these options are supported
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

      assert request.url.path == "/embeddings"
      assert request.method == :post
      assert request.options[:operation] == :embedding
      assert request.options[:model] == "openai/text-embedding-3-small"
      assert request.options[:text] == "Hello"
      assert request.options[:dimensions] == 16
      assert request.options[:encoding_format] == "float"
      assert request.options[:input_type] == "search_query"
    end

    test "encode_body includes OpenRouter embedding options" do
      mock_request = %Req.Request{
        options: [
          operation: :embedding,
          model: "openai/text-embedding-3-small",
          text: "Hello",
          dimensions: 16,
          encoding_format: "float",
          input_type: "search_query",
          openrouter_provider: %{order: ["openai"]},
          user: "test-user"
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

      routing_opts = %{
        openrouter_models: ["openai/gpt-4", "anthropic/claude-3-haiku"],
        openrouter_route: "fallback",
        openrouter_provider: %{require_parameters: true}
      }

      mock_request = %Req.Request{
        options:
          [
            context: context,
            model: model.model
          ] ++ Map.to_list(routing_opts)
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["models"] == ["openai/gpt-4", "anthropic/claude-3-haiku"]
      assert decoded["route"] == "fallback"
      assert decoded["provider"] == %{"require_parameters" => true}
    end

    test "transform parameters are encoded correctly" do
      {:ok, model} = ReqLLM.model("openrouter:anthropic/claude-3-haiku")
      context = context_fixture()

      transforms = ["middle-out", "prompt-simplify"]

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          openrouter_transforms: transforms
        ]
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

      mock_request = %Req.Request{
        options:
          [
            context: context,
            model: model.model
          ] ++ sampling_opts
      }

      updated_request = OpenRouter.encode_body(mock_request)
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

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

      request = Req.new() |> OpenRouter.attach(model, opts)

      # Check that headers were added
      headers = Map.new(request.headers)
      assert headers["http-referer"] == ["https://myapp.com"]
      assert headers["x-title"] == ["My Cool App"]
    end
  end
end

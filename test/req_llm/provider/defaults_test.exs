defmodule ReqLLM.Provider.DefaultsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Defaults.ResponseBuilder
  alias ReqLLM.StreamChunk
  alias ReqLLM.Test.Helpers

  @billing_model %LLMDB.Model{
    provider: :openai,
    id: "parser-test",
    pricing: %{
      components: [
        %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.0},
        %{id: "token.output", kind: "token", per: 1_000_000, rate: 1.0}
      ]
    }
  }

  test "schema tools preserve explicit choices, callbacks and non-object schemas" do
    alias ReqLLM.Provider.StructuredOutput

    schema = %{"type" => "array", "items" => %{"type" => "string"}}
    assert StructuredOutput.require_all_properties(schema) == schema

    {:ok, compiled} = ReqLLM.Schema.compile(city: [type: :string])

    opts =
      StructuredOutput.inject_tool([compiled_schema: compiled], "unused",
        tool_choice: "auto",
        max_tokens_default: false
      )

    assert opts[:tool_choice] == "auto"
    assert [tool] = opts[:tools]
    assert {:ok, "structured output generated"} = tool.callback.(%{city: "Chicago"})
  end

  describe "Finch options" do
    test "resolves application pool and timeout defaults" do
      {finch_name, finch_opts, build_opts} =
        Pool.resolve_finch_options(%{}, pool_timeout: 30_000)

      assert finch_name == ReqLLM.Application.finch_name()
      assert finch_opts[:pool_timeout] == 30_000
      assert finch_opts[:receive_timeout] == 30_000
      assert build_opts == []
    end

    test "merges caller Finch options with request defaults" do
      request_options = %{finch: [name: MyApp.CustomFinch, pool_tag: :bulk]}

      {finch_name, finch_opts, build_opts} =
        Pool.resolve_finch_options(request_options, pool_timeout: 30_000)

      assert finch_name == MyApp.CustomFinch
      assert finch_opts[:pool_timeout] == 30_000
      assert build_opts == [pool_tag: :bulk]
    end

    test "lets caller Finch options set custom pool timeout" do
      request_options = %{finch: [name: MyApp.CustomFinch, pool_timeout: 60_000]}

      {finch_name, finch_opts, _build_opts} = Pool.resolve_finch_options(request_options, [])

      assert finch_name == MyApp.CustomFinch
      assert finch_opts[:pool_timeout] == 60_000
    end

    test "normalizes atom pool names and clamps infinite receive_timeout pool_timeout" do
      {finch_name, finch_opts, build_opts} =
        Pool.resolve_finch_options(%{finch: MyApp.CustomFinch, receive_timeout: :infinity}, [])

      assert finch_name == MyApp.CustomFinch
      assert finch_opts[:receive_timeout] == :infinity
      assert finch_opts[:pool_timeout] == 30_000
      assert build_opts == []
    end

    test "builds dynamic Finch pool options with pool_max_idle_time" do
      pool_opts = Pool.pool_options(%{pool_max_idle_time: 10_000})

      assert pool_opts[:pool_max_idle_time] == 10_000
      assert pool_opts[:protocols] == [:http1]
    end
  end

  describe "default_build_body/4 embeddings" do
    @embedding_model %LLMDB.Model{provider: :openai, id: "embedding-model"}
    @text "Follow the white rabbit."

    test "includes dimensions from canonical embedding options" do
      assert Defaults.default_build_body(:embedding, @embedding_model, @text, dimensions: 32) ==
               %{model: "embedding-model", input: @text, dimensions: 32}
    end

    test "keeps provider-specific dimensions precedence" do
      opts = [dimensions: 32, provider_options: [dimensions: 64]]

      assert Defaults.default_build_body(:embedding, @embedding_model, @text, opts) ==
               %{model: "embedding-model", input: @text, dimensions: 64}
    end
  end

  describe "encode_context_to_openai_format/2" do
    test "encodes participant names normalized from generic message maps" do
      {:ok, context} =
        Context.normalize(%{role: :user, content: "Hello", name: "person_42"}, validate: false)

      assert Defaults.encode_context_to_openai_format(context, "gpt-4") == %{
               messages: [%{role: "user", content: "Hello", name: "person_42"}]
             }
    end

    test "encodes text content correctly" do
      test_cases = [
        {%Message{role: :user, content: "Hello"}, "Hello"},
        {%Message{role: :user, content: [%ContentPart{type: :text, text: "Hello"}]}, "Hello"},
        {%Message{
           role: :user,
           content: [
             %ContentPart{type: :text, text: "Hello"},
             %ContentPart{type: :text, text: "World"}
           ]
         }, [%{type: "text", text: "Hello"}, %{type: "text", text: "World"}]}
      ]

      for {message, expected_content} <- test_cases do
        context = %Context{messages: [message]}
        result = Defaults.encode_context_to_openai_format(context, "gpt-4")

        assert result == %{messages: [%{role: "user", content: expected_content}]}
      end
    end

    test "preserves cache_control metadata in content blocks" do
      content_with_cache = %ContentPart{
        type: :text,
        text: "Cached content",
        metadata: %{cache_control: %{type: "ephemeral"}}
      }

      message = %Message{
        role: :user,
        content: [
          content_with_cache,
          %ContentPart{type: :text, text: "Normal content"}
        ]
      }

      encoded_message = encode_message(message)
      [cached_block, normal_block] = encoded_message.content

      assert cached_block == %{
               type: "text",
               text: "Cached content",
               cache_control: %{type: "ephemeral"}
             }

      assert normal_block == %{type: "text", text: "Normal content"}
    end

    test "handles cache_control with TTL in metadata" do
      content_with_ttl = %ContentPart{
        type: :text,
        text: "Cached with TTL",
        metadata: %{cache_control: %{type: "ephemeral", ttl: 3600}}
      }

      message = %Message{role: :system, content: [content_with_ttl]}
      encoded_message = encode_message(message)

      assert encoded_message.content == [
               %{
                 type: "text",
                 text: "Cached with TTL",
                 cache_control: %{type: "ephemeral", ttl: 3600}
               }
             ]
    end

    test "handles string key cache_control in metadata" do
      content_with_string_key = %ContentPart{
        type: :text,
        text: "String key cache",
        metadata: %{"cache_control" => %{"type" => "ephemeral"}}
      }

      message = %Message{role: :user, content: [content_with_string_key]}
      encoded_message = encode_message(message)

      assert encoded_message.content == [
               %{
                 type: "text",
                 text: "String key cache",
                 cache_control: %{"type" => "ephemeral"}
               }
             ]
    end

    test "preserves explicit prompt cache breakpoints on supported content blocks" do
      breakpoint = %{mode: "explicit"}

      message = %Message{
        role: :user,
        content: [
          ContentPart.text("Stable text", %{prompt_cache_breakpoint: breakpoint}),
          ContentPart.image_url("https://example.com/image.png", %{
            "prompt_cache_breakpoint" => breakpoint
          }),
          ContentPart.file_id("file_123", %{prompt_cache_breakpoint: breakpoint})
        ]
      }

      encoded_message = encode_message(message, "gpt-5.6")

      assert [text_block, image_block, file_block] = encoded_message.content
      assert text_block.prompt_cache_breakpoint == breakpoint
      assert image_block.prompt_cache_breakpoint == breakpoint
      assert file_block.prompt_cache_breakpoint == breakpoint
    end

    test "ignores non-passthrough metadata keys" do
      content_with_extra_meta = %ContentPart{
        type: :text,
        text: "Has extra metadata",
        metadata: %{
          cache_control: %{type: "ephemeral"},
          custom_field: "should be ignored",
          another_field: 123
        }
      }

      message = %Message{role: :user, content: [content_with_extra_meta]}
      encoded_message = encode_message(message)
      [content_block] = encoded_message.content

      assert content_block == %{
               type: "text",
               text: "Has extra metadata",
               cache_control: %{type: "ephemeral"}
             }

      refute Map.has_key?(content_block, :custom_field)
      refute Map.has_key?(content_block, :another_field)
    end

    test "empty metadata does not add extra fields" do
      content_empty_meta = %ContentPart{type: :text, text: "No metadata", metadata: %{}}

      message = %Message{role: :user, content: [content_empty_meta]}
      encoded_message = encode_message(message)
      assert encoded_message.content == "No metadata"
    end

    test "preserves cache_control metadata in image content blocks" do
      image_data = <<0, 1, 2, 3>>

      image_with_cache =
        ContentPart.image(
          image_data,
          "image/png",
          %{cache_control: %{type: "ephemeral"}}
        )

      message = %Message{role: :user, content: [image_with_cache]}
      encoded_message = encode_message(message)
      [image_block] = encoded_message.content

      assert image_block.type == "image_url"
      assert image_block.cache_control == %{type: "ephemeral"}
      assert image_block.image_url.url == "data:image/png;base64,AAECAw=="
    end

    test "preserves cache_control metadata in image_url content blocks" do
      image_url_with_cache =
        ContentPart.image_url(
          "https://example.com/image.png",
          %{cache_control: %{type: "ephemeral"}}
        )

      message = %Message{role: :user, content: [image_url_with_cache]}
      encoded_message = encode_message(message)
      [image_block] = encoded_message.content

      assert image_block == %{
               type: "image_url",
               image_url: %{url: "https://example.com/image.png"},
               cache_control: %{type: "ephemeral"}
             }
    end

    test "encodes assistant tool call structs to OpenAI wire maps" do
      tool_call = ReqLLM.ToolCall.new("call_weather", "weather", ~s({"city":"Paris"}))
      message = %Message{role: :assistant, content: [], tool_calls: [tool_call]}
      encoded_message = encode_message(message)

      assert encoded_message.tool_calls == [
               %{
                 id: "call_weather",
                 type: "function",
                 function: %{name: "weather", arguments: ~s({"city":"Paris"})}
               }
             ]
    end

    test "preserves OpenAI image detail inside image_url payload" do
      image = ContentPart.image_url("https://example.com/image.png", %{"detail" => "high"})
      message = %Message{role: :user, content: [image]}
      encoded_message = encode_message(message)
      [image_block] = encoded_message.content

      assert image_block == %{
               type: "image_url",
               image_url: %{url: "https://example.com/image.png", detail: "high"}
             }
    end

    test "preserves OpenAI image detail inside inline image payload" do
      image = ContentPart.image(<<1, 2, 3>>, "image/png", %{detail: "high"})
      message = %Message{role: :user, content: [image]}
      encoded_message = encode_message(message)
      [image_block] = encoded_message.content

      assert image_block == %{
               type: "image_url",
               image_url: %{url: "data:image/png;base64,AQID", detail: "high"}
             }
    end

    test "encodes file id content parts to OpenAI file blocks" do
      file = ContentPart.file_id("file_123")
      message = %Message{role: :user, content: [file]}
      encoded_message = encode_message(message)
      [file_block] = encoded_message.content

      assert file_block == %{type: "file", file: %{file_id: "file_123"}}
    end

    test "raises for unsupported video_url content parts" do
      video_url_part = ContentPart.video_url("https://example.com/clip.mp4")

      message = %Message{role: :user, content: [video_url_part]}
      context = %Context{messages: [message]}

      assert_raise ReqLLM.Error.Invalid.Message,
                   ~r/Video URLs are not supported for this provider/,
                   fn ->
                     Defaults.encode_context_to_openai_format(context, "gpt-4")
                   end
    end

    test "mixed content with cache_control on different types" do
      text_cached = ContentPart.text("Cached text", %{cache_control: %{type: "ephemeral"}})

      image_cached =
        ContentPart.image_url("https://example.com/img.png", %{
          cache_control: %{type: "ephemeral"}
        })

      text_normal = ContentPart.text("Normal text")

      message = %Message{role: :user, content: [text_cached, image_cached, text_normal]}
      encoded_message = encode_message(message)
      [text_block, image_block, normal_block] = encoded_message.content

      assert text_block.cache_control == %{type: "ephemeral"}
      assert image_block.cache_control == %{type: "ephemeral"}
      refute Map.has_key?(normal_block, :cache_control)
    end

    test "encodes tool calls correctly" do
      message_tool_calls = %Message{
        role: :assistant,
        content: [],
        tool_calls: [
          %{
            id: "call_123",
            type: "function",
            function: %{name: "get_weather", arguments: ~s({"city":"New York"})}
          }
        ]
      }

      expected_message_result = %{
        messages: [
          %{
            role: "assistant",
            content: "",
            tool_calls: [
              %{
                id: "call_123",
                type: "function",
                function: %{name: "get_weather", arguments: ~s({"city":"New York"})}
              }
            ]
          }
        ]
      }

      assert Defaults.encode_context_to_openai_format(
               %Context{messages: [message_tool_calls]},
               "gpt-4"
             ) == expected_message_result
    end

    test "encodes normalized reasoning_details for round-trip preservation" do
      reasoning_details = [
        %ReasoningDetails{
          text: "hidden thought",
          signature: "sig-123",
          encrypted?: true,
          provider: :openrouter,
          format: "google-gemini-v1",
          index: 0,
          provider_data: %{"type" => "encrypted_thought", "data" => "abc123"}
        }
      ]

      message = %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: "I'll help with that."}],
        reasoning_details: reasoning_details
      }

      context = %Context{messages: [message]}

      result =
        Defaults.encode_context_to_openai_format(context, "gemini-2.5-flash",
          encode_reasoning_details?: true
        )

      [encoded_message] = result.messages

      assert encoded_message.reasoning_details == [
               %{
                 "type" => "encrypted_thought",
                 "data" => "abc123",
                 "text" => "hidden thought",
                 "signature" => "sig-123",
                 "signature_encrypted" => true,
                 "format" => "google-gemini-v1",
                 "index" => 0
               }
             ]

      assert encoded_message.role == "assistant"
      assert encoded_message.content == "I'll help with that."
    end

    test "does not include reasoning_details key when nil" do
      message = %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: "Hello"}],
        reasoning_details: nil
      }

      encoded_message = encode_message(message)

      refute Map.has_key?(encoded_message, :reasoning_details)
    end

    test "does not include reasoning_details key when empty list" do
      message = %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: "Hello"}],
        reasoning_details: []
      }

      encoded_message = encode_message(message)

      refute Map.has_key?(encoded_message, :reasoning_details)
    end

    test "strips :thinking content parts from encoding and emits reasoning_content for assistant" do
      message = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "Let me reason about this..."},
          %ContentPart{type: :text, text: "Here is the answer."}
        ]
      }

      encoded_message = encode_message(message)
      assert encoded_message.content == "Here is the answer."
      assert encoded_message.reasoning_content == "Let me reason about this..."
    end

    test "joins multiple thinking parts into single reasoning_content" do
      message = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "Step 1: analyze"},
          %ContentPart{type: :thinking, text: "Step 2: conclude"},
          %ContentPart{type: :text, text: "Final answer."}
        ]
      }

      encoded_message = encode_message(message)
      assert encoded_message.content == "Final answer."
      assert encoded_message.reasoning_content == "Step 1: analyzeStep 2: conclude"
    end

    test "does not emit reasoning_content for non-assistant roles" do
      message = %Message{
        role: :user,
        content: [
          %ContentPart{type: :thinking, text: "User-provided thought"},
          %ContentPart{type: :text, text: "Hello"}
        ]
      }

      encoded_message = encode_message(message)
      assert encoded_message.content == "Hello"
      refute Map.has_key?(encoded_message, :reasoning_content)
    end

    test "preserves tool_calls alongside reasoning_content for assistant" do
      message = %Message{
        role: :assistant,
        content: [
          %ContentPart{type: :thinking, text: "Internal chain-of-thought"}
        ],
        tool_calls: [
          %{
            id: "call_abc",
            type: "function",
            function: %{name: "get_weather", arguments: ~s({"city":"NYC"})}
          }
        ]
      }

      encoded_message = encode_message(message)
      assert encoded_message.content == ""
      assert encoded_message.tool_calls == message.tool_calls
      assert encoded_message.reasoning_content == "Internal chain-of-thought"
    end

    test "collapses empty content list to empty string" do
      message = %Message{role: :assistant, content: []}

      encoded_message = encode_message(message)
      assert encoded_message.content == ""
    end

    test "leaves message metadata out of a tool result built from a map" do
      tool_message = patient_result()

      encoded_message = encode_message(tool_message)
      assert encoded_message.tool_call_id == "call_1"
      refute Map.has_key?(encoded_message, :metadata)
      assert encoded_message.name == "identify_patient"
      assert Jason.decode!(encoded_message.content) == %{"found" => false, "patients" => []}
      assert ReqLLM.ToolResult.output_from_message(tool_message) == %{found: false, patients: []}
    end

    test "keeps message metadata when include_metadata? is true" do
      tool_message = patient_result()

      result =
        Defaults.encode_context_to_openai_format(
          %Context{messages: [tool_message]},
          "gemini-2.5-flash",
          include_metadata?: true
        )

      [encoded_message] = result.messages

      assert ReqLLM.ToolResult.output_from_message(encoded_message) == %{
               found: false,
               patients: []
             }
    end
  end

  describe "default_build_body/4 tool results" do
    test "sends no message metadata for a tool result built from a map" do
      context =
        Context.new([
          Context.user("Find the patient"),
          Context.assistant("",
            tool_calls: [
              %ReqLLM.ToolCall{
                id: "call_1",
                type: "function",
                function: %{name: "identify_patient", arguments: ~s({"name":"Ana"})}
              }
            ]
          ),
          patient_result()
        ])

      model = %LLMDB.Model{provider: :openai, id: "gpt-4o"}

      body =
        Defaults.default_build_body(:chat, model, context, stream: false)
        |> Jason.encode!()
        |> Jason.decode!()

      assert [user, assistant, result] = body["messages"]
      assert user == %{"role" => "user", "content" => "Find the patient"}
      assert assistant["role"] == "assistant"
      assert [%{"id" => "call_1", "function" => function}] = assistant["tool_calls"]
      assert function == %{"name" => "identify_patient", "arguments" => ~s({"name":"Ana"})}
      refute Enum.any?(body["messages"], &Map.has_key?(&1, "metadata"))

      assert %{
               "role" => "tool",
               "tool_call_id" => "call_1",
               "name" => "identify_patient",
               "content" => content
             } = result

      assert Jason.decode!(content) == %{"found" => false, "patients" => []}
    end
  end

  describe "decode_response_body_openai_format/2" do
    setup :openai_response

    test "decodes text, token usage and a stop reason", %{model: model} do
      body = %{
        "id" => "chatcmpl-123",
        "model" => "gpt-4",
        "choices" => [%{"message" => %{"content" => "Hello there!"}, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
      }

      assert {:ok, response} = Defaults.decode_response_body_openai_format(body, model)
      assert response.id == "chatcmpl-123"
      assert response.finish_reason == :stop
      assert response.message.content == [%ContentPart{type: :text, text: "Hello there!"}]

      assert response.usage == %{
               input_tokens: 10,
               output_tokens: 5,
               total_tokens: 15,
               reasoning_tokens: 0,
               cached_tokens: 0
             }
    end

    test "keeps the tool call ID, function and arguments", %{model: model} do
      call = %{
        "id" => "call_123",
        "type" => "function",
        "function" => %{"name" => "get_weather", "arguments" => ~s({"city":"New York"})}
      }

      body = %{
        "id" => "chatcmpl-456",
        "choices" => [%{"message" => %{"tool_calls" => [call]}, "finish_reason" => "tool_calls"}]
      }

      assert {:ok, response} = Defaults.decode_response_body_openai_format(body, model)
      assert response.id == "chatcmpl-456"
      assert response.finish_reason == :tool_calls
      assert [tool_call] = response.message.tool_calls
      assert tool_call.function.name == "get_weather"
      assert Jason.decode!(tool_call.function.arguments) == %{"city" => "New York"}
      assert tool_call.id == "call_123"
    end

    test "uses the request model when the body omits identifiers and usage", %{model: model} do
      body = %{"choices" => [%{"message" => %{"content" => "Hello"}}]}
      assert {:ok, response} = Defaults.decode_response_body_openai_format(body, model)
      assert response.id == "unknown"
      assert response.model == "gpt-4"
      assert response.finish_reason == nil

      assert response.usage == %{
               input_tokens: 0,
               output_tokens: 0,
               total_tokens: 0,
               reasoning_tokens: 0,
               cached_tokens: 0,
               usage_reported: %{input: false, output: false}
             }
    end

    test "decodes prompt cache write usage", %{model: model} do
      response_data = %{
        "choices" => [%{"message" => %{"content" => "Cached"}, "finish_reason" => "stop"}],
        "usage" => %{
          "prompt_tokens" => 2_000,
          "completion_tokens" => 10,
          "total_tokens" => 2_010,
          "prompt_tokens_details" => %{
            "cached_tokens" => 1_200,
            "cache_write_tokens" => 800
          }
        }
      }

      assert {:ok, response} = Defaults.decode_response_body_openai_format(response_data, model)
      assert response.usage.cached_tokens == 1_200
      assert response.usage.cache_creation_tokens == 800
    end

    test "preserves DeepSeek cache hits and prefers explicit Chat cache counters", %{model: model} do
      usage = %{
        "prompt_tokens" => 100,
        "completion_tokens" => 12,
        "prompt_cache_hit_tokens" => 60
      }

      for {reported, expected} <- [
            {usage, 60},
            {Map.put(usage, "prompt_tokens_details", %{"cached_tokens" => 0}), 0}
          ] do
        decoded = decode_usage(model, reported)
        assert decoded.cached_tokens == expected
        assert decoded.input_tokens == 100
      end
    end

    test "keeps partial token usage in buffered and streamed responses", %{model: model} do
      for {usage, input, output, reported} <- [
            {%{"prompt_tokens" => 7}, 7, 0, %{input: true, output: false}},
            {%{"completion_tokens" => 3}, 0, 3, %{input: false, output: true}},
            {%{"prompt_tokens" => nil, "completion_tokens" => 3, "total_tokens" => 3}, 0, 3,
             %{input: false, output: true}},
            {%{"prompt_tokens" => "7", "completion_tokens" => "3"}, 7, 3,
             %{input: true, output: true}}
          ] do
        decoded = decode_usage(model, usage)
        assert decoded.input_tokens == input
        assert decoded.output_tokens == output
        assert decoded.total_tokens == input + output
        assert ReqLLM.Usage.normalize(decoded).usage_reported == reported
      end
    end

    test "keeps tool-use input tokens in buffered and streamed responses", %{model: model} do
      usage = %{
        "prompt_tokens" => 31,
        "completion_tokens" => 150,
        "tool_use_input_tokens" => "73",
        "total_tokens" => 254
      }

      decoded = decode_usage(model, usage)
      assert decoded.tool_use_input_tokens == 73
      refute Map.has_key?(decoded, "tool_use_input_tokens")
    end

    test "keeps invalid counters and marks malformed details as incomplete", %{model: model} do
      for usage <- [
            %{"prompt_tokens" => "invalid", "completion_tokens" => 3},
            %{"prompt_tokens" => false, "completion_tokens" => 3},
            %{
              "prompt_tokens" => 7,
              "completion_tokens" => 3,
              "tool_use_input_tokens" => false
            },
            %{
              "prompt_tokens" => 7,
              "completion_tokens" => 3,
              "prompt_tokens_details" => "invalid"
            },
            %{
              "prompt_tokens" => 7,
              "completion_tokens" => 3,
              "completion_tokens_details" => false
            },
            %{
              "prompt_tokens" => 7,
              "completion_tokens" => 3,
              "prompt_tokens_details" => %{"cached_tokens" => false}
            }
          ] do
        decoded = decode_usage(model, usage)
        normalized = ReqLLM.Usage.normalize(decoded)
        assert {:ok, nil} = ReqLLM.Billing.calculate(normalized, @billing_model)
      end
    end

    test "provider extras cannot replace canonical token or billing facts", %{model: model} do
      usage = %{
        "prompt_tokens" => false,
        "completion_tokens" => 3,
        "prompt_tokens_details" => "invalid",
        "input" => 0,
        "input_tokens" => 0,
        "output" => 0,
        "usage_reported" => %{input: true, output: true},
        "billing_usage_complete" => true,
        "cost" => 0.25,
        "cache_storage_token_hours" => 10
      }

      decoded = decode_usage(model, usage)
      normalized = ReqLLM.Usage.normalize(decoded)

      assert normalized.input_tokens == false
      assert normalized.output_tokens == 3
      assert normalized.billing_usage_complete == false
      assert decoded["cost"] == 0.25
      assert decoded["cache_storage_token_hours"] == 10
      refute Map.has_key?(decoded, "usage_reported")
      assert {:ok, nil} = ReqLLM.Billing.calculate(normalized, @billing_model)
    end

    test "decodes reasoning_details to normalized structs", %{model: model} do
      response_data = %{
        "id" => "chatcmpl-reasoning",
        "model" => "openai/gpt-5-mini-2025-08-07",
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => nil,
              "reasoning" => "I should answer briefly.",
              "reasoning_details" => [
                %{
                  "type" => "reasoning.text",
                  "format" => "openrouter-v1",
                  "index" => 0,
                  "text" => "I should answer briefly.",
                  "signature" => "sig-abc",
                  "signature_encrypted" => true,
                  "provider_extra" => %{"kept" => true}
                }
              ]
            },
            "finish_reason" => "length"
          }
        ]
      }

      {:ok, result} = Defaults.decode_response_body_openai_format(response_data, model)

      assert ReqLLM.Response.thinking(result) == "I should answer briefly."
      assert [%ReasoningDetails{} = detail] = result.message.reasoning_details
      assert detail.text == "I should answer briefly."
      assert detail.signature == "sig-abc"
      assert detail.encrypted? == true
      assert detail.provider == :openai
      assert detail.format == "openrouter-v1"
      assert detail.index == 0

      assert detail.provider_data == %{
               "type" => "reasoning.text",
               "provider_extra" => %{"kept" => true}
             }
    end

    test "decodes tool calls without type field (Mistral format)", %{model: model} do
      response_data = %{
        "id" => "chatcmpl-mistral",
        "choices" => [
          %{
            "message" => %{
              "tool_calls" => [
                %{
                  "id" => "lVauww8VE",
                  "function" => %{
                    "name" => "get_weather",
                    "arguments" => ~s({"city":"Paris"})
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ]
      }

      {:ok, result} = Defaults.decode_response_body_openai_format(response_data, model)

      assert result.finish_reason == :tool_calls
      assert [tool_call] = result.message.tool_calls
      assert tool_call.function.name == "get_weather"
      assert Jason.decode!(tool_call.function.arguments) == %{"city" => "Paris"}
      assert tool_call.id == "lVauww8VE"
    end

    test "marks non-object tool-call arguments as invalid in buffered responses", %{
      model: model
    } do
      for raw <- [~s(["Paris"]), ~s("Paris"), "42", "null"] do
        {:ok, result} =
          Defaults.decode_response_body_openai_format(tool_call_response(raw), model)

        assert [tool_call] = result.message.tool_calls
        assert Jason.decode!(tool_call.function.arguments) == %{}

        assert ReqLLM.ToolCall.metadata(tool_call) == %{invalid_arguments: true}
      end
    end

    test "keeps object tool-call arguments unflagged in buffered responses", %{model: model} do
      for raw <- [~s({"city":"Paris"}), "{}"] do
        {:ok, result} =
          Defaults.decode_response_body_openai_format(tool_call_response(raw), model)

        assert [tool_call] = result.message.tool_calls
        assert tool_call.function.arguments == raw
        assert ReqLLM.ToolCall.metadata(tool_call) == %{}
      end
    end

    test "keeps malformed tool-call arguments raw and flagged in buffered responses", %{
      model: model
    } do
      raw = ~s({"city":)

      {:ok, result} = Defaults.decode_response_body_openai_format(tool_call_response(raw), model)

      assert [tool_call] = result.message.tool_calls
      assert tool_call.function.arguments == raw
      assert ReqLLM.ToolCall.metadata(tool_call) == %{invalid_arguments: true}
    end

    test "decodes nested thinking chunks from Mistral responses" do
      model = %LLMDB.Model{provider: :mistral, id: "mistral-medium-2604"}

      response_data = %{
        "id" => "chatcmpl-mistral-reasoning",
        "model" => "mistral-medium-2604",
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => [
                %{
                  "type" => "thinking",
                  "thinking" => [
                    %{"type" => "text", "text" => "Okay"},
                    %{"type" => "text", "text" => ", let me plan this."}
                  ]
                },
                %{"type" => "text", "text" => "Build a broad foundation first."}
              ]
            },
            "finish_reason" => "stop"
          }
        ]
      }

      {:ok, result} = Defaults.decode_response_body_openai_format(response_data, model)

      assert ReqLLM.Response.thinking(result) == "Okay, let me plan this."
      assert ReqLLM.Response.text(result) == "Build a broad foundation first."
    end

    test "decodes generated images from OpenRouter responses" do
      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-3-pro-image"}
      image_data = <<255, 216, 255, 224>>
      data_uri = "data:image/jpeg;base64,#{Base.encode64(image_data)}"
      invalid_data_uri = "data:image/png;base64,not-valid-base64!"

      response_data = %{
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => "",
              "images" => [
                %{"type" => "image_url", "image_url" => %{"url" => data_uri}},
                %{
                  "type" => "image_url",
                  "image_url" => %{
                    "url" => "https://example.com/generated.png",
                    "detail" => "high"
                  }
                },
                %{"type" => "image_url", "image_url" => %{"url" => invalid_data_uri}}
              ]
            },
            "finish_reason" => "stop"
          }
        ]
      }

      {:ok, result} = Defaults.decode_response_body_openai_format(response_data, model)

      assert ReqLLM.Response.images(result) == [
               ContentPart.image(image_data, "image/jpeg"),
               ContentPart.image_url("https://example.com/generated.png", %{"detail" => "high"}),
               ContentPart.image_url(invalid_data_uri)
             ]
    end
  end

  describe "default_decode_stream_event/2" do
    setup :openai_response

    test "decodes streaming events correctly", %{model: model} do
      content_event = %{data: %{"choices" => [%{"delta" => %{"content" => "Hello"}}]}}

      assert Defaults.default_decode_stream_event(content_event, model) == [
               %StreamChunk{type: :content, text: "Hello"}
             ]

      tool_event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{
                    "id" => "call_123",
                    "type" => "function",
                    "function" => %{
                      "name" => "get_weather",
                      "arguments" => ~s({"city":"New York"})
                    }
                  }
                ]
              }
            }
          ]
        }
      }

      [chunk] = Defaults.default_decode_stream_event(tool_event, model)
      assert chunk.type == :tool_call
      assert chunk.name == "get_weather"
      assert chunk.arguments == %{"city" => "New York"}
      assert chunk.metadata == %{id: "call_123"}
    end

    test "carries the provider response id on finish and usage metadata", %{model: model} do
      content_event = %{
        data: %{"id" => "chatcmpl-123", "choices" => [%{"delta" => %{"content" => "Hello"}}]}
      }

      assert [%StreamChunk{type: :content, text: "Hello"}] =
               Defaults.default_decode_stream_event(content_event, model)

      finish_event = %{
        data: %{
          "id" => "chatcmpl-123",
          "choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]
        }
      }

      assert [
               %StreamChunk{
                 type: :meta,
                 metadata: %{response_id: "chatcmpl-123", finish_reason: :stop}
               }
             ] =
               Defaults.default_decode_stream_event(finish_event, model)

      usage_event = %{
        data: %{
          "id" => "chatcmpl-123",
          "choices" => [],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        }
      }

      assert [%StreamChunk{type: :meta, metadata: %{response_id: "chatcmpl-123", usage: _}}] =
               Defaults.default_decode_stream_event(usage_event, model)
    end

    test "handles edge cases gracefully", %{model: model} do
      assert Defaults.default_decode_stream_event(%{data: %{}}, model) == []
      assert Defaults.default_decode_stream_event(%{}, model) == []
      assert Defaults.default_decode_stream_event("invalid", model) == []

      invalid_json_event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{
                    "id" => "call_123",
                    "type" => "function",
                    "function" => %{"name" => "get_weather", "arguments" => "invalid json"}
                  }
                ]
              }
            }
          ]
        }
      }

      [chunk] = Defaults.default_decode_stream_event(invalid_json_event, model)
      assert chunk.type == :tool_call
      assert chunk.arguments == %{}
      assert chunk.metadata.invalid_arguments
    end

    test "normalizes non-object tool arguments in streaming deltas", %{model: model} do
      scalar_args_event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{
                    "id" => "call_scalar",
                    "type" => "function",
                    "function" => %{"name" => "get_weather", "arguments" => ~s("Paris")}
                  }
                ]
              }
            }
          ]
        }
      }

      [chunk] = Defaults.default_decode_stream_event(scalar_args_event, model)
      assert chunk.type == :tool_call
      assert chunk.arguments == %{}
      assert chunk.metadata.id == "call_scalar"
      assert chunk.metadata.invalid_arguments
      assert chunk.metadata.raw_arguments == ~s("Paris")
      assert chunk.metadata.decoded_arguments == "Paris"
    end

    test "decodes streaming tool calls without type field (Mistral format)", %{model: model} do
      mistral_event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{
                    "id" => "lVauww8VE",
                    "index" => 0,
                    "function" => %{
                      "name" => "get_weather",
                      "arguments" => ~s({"city":"Paris"})
                    }
                  }
                ]
              }
            }
          ]
        }
      }

      [chunk] = Defaults.default_decode_stream_event(mistral_event, model)
      assert chunk.type == :tool_call
      assert chunk.name == "get_weather"
      assert chunk.arguments == %{"city" => "Paris"}
      assert chunk.metadata == %{id: "lVauww8VE", index: 0}
    end

    test "decodes nested thinking chunks from Mistral streaming deltas" do
      model = %LLMDB.Model{provider: :mistral, id: "mistral-medium-2604"}

      mistral_event = %{
        data: %{
          "choices" => [
            %{
              "index" => 0,
              "delta" => %{
                "content" => [
                  %{
                    "type" => "thinking",
                    "thinking" => [
                      %{"type" => "text", "text" => "Okay"},
                      %{"type" => "text", "text" => ", streaming thoughts."}
                    ]
                  },
                  %{"type" => "text", "text" => "Then answer."}
                ]
              },
              "finish_reason" => nil
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(mistral_event, model)

      assert [
               %StreamChunk{type: :thinking, text: "Okay"},
               %StreamChunk{type: :thinking, text: ", streaming thoughts."},
               %StreamChunk{type: :content, text: "Then answer."}
             ] = chunks
    end

    test "retains generated images from OpenRouter streaming deltas" do
      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-3-pro-image"}
      image_data = <<255, 216, 255, 224>>
      data_uri = "data:image/jpeg;base64,#{Base.encode64(image_data)}"

      event = %{
        data: %{
          "choices" => [
            %{
              "index" => 0,
              "finish_reason" => nil,
              "delta" => %{
                "role" => "assistant",
                "content" => "",
                "images" => [
                  %{"type" => "image_url", "image_url" => %{"url" => data_uri}}
                ]
              }
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert [
               %{
                 type: :content_part,
                 content_part: %ContentPart{
                   type: :image,
                   data: ^image_data,
                   media_type: "image/jpeg"
                 }
               }
             ] = chunks

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{},
          context: Context.new([]),
          model: model
        )

      assert ReqLLM.Response.images(response) == [
               ContentPart.image(image_data, "image/jpeg")
             ]
    end

    test "emits text and images from the same streaming delta" do
      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-3-pro-image"}
      image_url = "https://example.com/generated.png"

      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "content" => "Generated image:",
                "images" => [
                  %{"type" => "image_url", "image_url" => %{"url" => image_url}}
                ]
              }
            }
          ]
        }
      }

      assert [
               %StreamChunk{type: :content, text: "Generated image:"},
               %StreamChunk{
                 type: :content_part,
                 content_part: %ContentPart{type: :image_url, url: ^image_url}
               }
             ] = Defaults.default_decode_stream_event(event, model)
    end

    test "preserves image and text order in streaming responses" do
      model = %LLMDB.Model{provider: :openrouter, id: "google/gemini-3-pro-image"}
      first_image = ContentPart.image(<<1>>, "image/png")
      second_image = ContentPart.image(<<2>>, "image/png")

      chunks = [
        StreamChunk.content_part(first_image),
        StreamChunk.text("First caption"),
        StreamChunk.content_part(second_image),
        StreamChunk.text("Second "),
        StreamChunk.text("caption")
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{},
          context: Context.new([]),
          model: model
        )

      assert response.message.content == [
               first_image,
               ContentPart.text("First caption"),
               second_image,
               ContentPart.text("Second caption")
             ]
    end

    test "handles nil tool names in streaming deltas", %{model: model} do
      nil_name_event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "tool_calls" => [
                  %{
                    "id" => "call_nil",
                    "type" => "function",
                    "index" => 0,
                    "function" => %{"name" => nil, "arguments" => "{}"}
                  }
                ]
              }
            }
          ]
        }
      }

      [chunk] = Defaults.default_decode_stream_event(nil_name_event, model)
      assert chunk.type == :meta
    end

    test "extracts reasoning_details from delta as meta chunk", %{model: model} do
      reasoning_details = [
        %{"type" => "encrypted_thought", "data" => "abc123"},
        %{"type" => "encrypted_thought", "data" => "def456"}
      ]

      chunks = decode_choice(model, %{"reasoning_details" => reasoning_details})
      assert [%StreamChunk{type: :meta, metadata: meta}] = chunks
      assert [%ReasoningDetails{}, %ReasoningDetails{}] = meta.reasoning_details
      assert Enum.map(meta.reasoning_details, & &1.provider_data) == reasoning_details
      assert Enum.map(meta.reasoning_details, & &1.provider) == [:openai, :openai]
    end

    test "emits reasoning_details alongside content chunks", %{model: model} do
      reasoning_details = [%{"type" => "thought", "signature" => "xyz789"}]

      delta = %{"content" => "Hello world", "reasoning_details" => reasoning_details}

      assert [
               %StreamChunk{type: :content, text: "Hello world"},
               %StreamChunk{type: :meta} = meta_chunk
             ] =
               decode_choice(model, delta)

      assert [%ReasoningDetails{} = detail] = meta_chunk.metadata.reasoning_details
      assert detail.provider_data == %{"type" => "thought"}
      assert detail.signature == "xyz789"
      assert detail.provider == :openai
    end

    test "does not emit reasoning_details meta when list is empty", %{model: model} do
      delta = %{"content" => "Hello", "reasoning_details" => []}
      assert decode_choice(model, delta) == [%StreamChunk{type: :content, text: "Hello"}]
    end

    test "reasoning_details included with finish_reason meta", %{model: model} do
      reasoning_details = [%{"type" => "thought", "data" => "final"}]

      delta = %{"reasoning_details" => reasoning_details}

      assert [
               %StreamChunk{type: :meta, metadata: reasoning},
               %StreamChunk{type: :meta, metadata: finish}
             ] =
               decode_choice(model, delta, %{"finish_reason" => "stop"})

      assert [%ReasoningDetails{} = detail] = reasoning.reasoning_details
      assert detail.provider_data == %{"type" => "thought", "data" => "final"}
      assert detail.provider == :openai
      assert finish.finish_reason == :stop
      refute Map.get(finish, :terminal?)
    end

    test "finish_reason chunk is not terminal - a usage chunk may still follow", %{model: model} do
      assert [%StreamChunk{type: :meta, metadata: finish}] =
               decode_choice(model, %{}, %{"finish_reason" => "tool_calls"})

      assert finish.finish_reason == :tool_calls
      refute Map.get(finish, :terminal?)

      usage_event = %{
        data: %{
          "choices" => [],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
        }
      }

      assert [usage_chunk] = Defaults.default_decode_stream_event(usage_event, model)
      assert usage_chunk.metadata.terminal? == true
      assert %{input_tokens: 10, output_tokens: 5, total_tokens: 15} = usage_chunk.metadata.usage
    end

    test "emits terminal error chunk for SSE error event with nested message", %{model: model} do
      error_event = %{
        data: %{
          "error" => %{
            "message" =>
              "The number of tokens to keep from the initial prompt is greater than the context length (n_keep: 6141 >= n_ctx: 4096)"
          }
        }
      }

      assert [chunk] = Defaults.default_decode_stream_event(error_event, model)
      assert chunk.type == :meta
      assert chunk.metadata.finish_reason == :error
      assert chunk.metadata.terminal? == true

      assert chunk.metadata.error =~
               "The number of tokens to keep from the initial prompt is greater than the context length"
    end

    test "emits terminal error chunk for SSE error event with bare string", %{model: model} do
      error_event = %{data: %{"error" => "rate limit exceeded"}}

      assert [chunk] = Defaults.default_decode_stream_event(error_event, model)
      assert chunk.type == :meta
      assert chunk.metadata.finish_reason == :error
      assert chunk.metadata.error == "rate limit exceeded"
      assert chunk.metadata.terminal? == true
    end

    test "error event takes precedence over choices in same payload", %{model: model} do
      mixed_event = %{
        data: %{
          "error" => %{"message" => "boom"},
          "choices" => [%{"delta" => %{"content" => "ignored"}}]
        }
      }

      assert [chunk] = Defaults.default_decode_stream_event(mixed_event, model)
      assert chunk.type == :meta
      assert chunk.metadata.finish_reason == :error
      assert chunk.metadata.error == "boom"
    end

    test "does not match error event when message is non-string and no fallback hits",
         %{model: model} do
      weird_event = %{data: %{"error" => %{"message" => %{"nested" => "thing"}}}}

      assert Defaults.default_decode_stream_event(weird_event, model) == []
    end
  end

  describe "ResponseBuilder reasoning_details accumulation" do
    setup :openai_response

    test "accumulates reasoning_details from meta chunks", %{model: model, context: context} do
      reasoning_details = [
        %ReasoningDetails{
          provider: :openai,
          provider_data: %{"type" => "encrypted_thought", "data" => "abc123"}
        },
        %ReasoningDetails{
          provider: :openai,
          provider_data: %{"type" => "encrypted_thought", "data" => "def456"}
        }
      ]

      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.meta(%{reasoning_details: reasoning_details})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.message.reasoning_details == reasoning_details
    end

    test "accumulates reasoning_details from multiple meta chunks", %{
      model: model,
      context: context
    } do
      details1 = [
        %ReasoningDetails{
          provider: :openai,
          provider_data: %{"type" => "thought", "data" => "first"}
        }
      ]

      details2 = [
        %ReasoningDetails{
          provider: :openai,
          provider_data: %{"type" => "thought", "data" => "second"}
        }
      ]

      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.meta(%{reasoning_details: details1}),
        StreamChunk.text(" world"),
        StreamChunk.meta(%{reasoning_details: details2})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.message.reasoning_details == details1 ++ details2
    end

    test "sets reasoning_details to nil when no meta chunks have reasoning_details", %{
      model: model,
      context: context
    } do
      chunks = [
        StreamChunk.text("Hello world")
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.message.reasoning_details == nil
    end

    test "handles empty reasoning_details list in meta chunk", %{model: model, context: context} do
      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.meta(%{reasoning_details: []})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.message.reasoning_details == nil
    end

    test "preserves reasoning_details alongside tool calls", %{model: model, context: context} do
      reasoning_details = [
        %ReasoningDetails{
          provider: :openai,
          signature: "xyz",
          provider_data: %{"type" => "thought"}
        }
      ]

      chunks = [
        StreamChunk.tool_call("get_weather", %{"city" => "NYC"}, %{id: "call_123"}),
        StreamChunk.meta(%{reasoning_details: reasoning_details})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.message.reasoning_details == reasoning_details
      assert length(response.message.tool_calls) == 1
    end

    test "preserves tool call metadata while normalizing", %{model: model, context: context} do
      chunks = [
        StreamChunk.tool_call("get_weather", %{}, %{id: "call_123", index: 0}),
        StreamChunk.meta(%{tool_call_args: %{index: 0, fragment: "{not-json"}})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert [tool_call] = response.message.tool_calls
      assert tool_call.function.metadata.error == {:args_lost, :json_decode_error}
      assert ReqLLM.ToolCall.to_map(tool_call).metadata.error == {:args_lost, :json_decode_error}
    end

    test "preserves non-error tool metadata while normalizing", %{model: model, context: context} do
      chunks = [
        StreamChunk.tool_call("search", %{"query" => "docs"}, %{
          id: "call_meta",
          index: 0,
          thought_signature: "sig_123",
          done_at_unix_nano: 123
        })
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert [tool_call] = response.message.tool_calls
      assert tool_call.function.metadata == %{thought_signature: "sig_123"}
      assert ReqLLM.ToolCall.to_map(tool_call).metadata == %{thought_signature: "sig_123"}
    end
  end

  describe "ResponseBuilder logprobs accumulation" do
    setup :openai_response

    test "sets provider_meta logprobs from meta chunks", %{model: model, context: context} do
      tokens = [
        %{"token" => "Hello", "logprob" => -0.5, "bytes" => [72, 101, 108, 108, 111]},
        %{"token" => " world", "logprob" => -0.3, "bytes" => [32, 119, 111, 114, 108, 100]}
      ]

      chunks = [
        StreamChunk.text("Hello world"),
        StreamChunk.meta(%{logprobs: tokens})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.provider_meta[:logprobs] == tokens
    end

    test "accumulates logprobs across multiple meta chunks", %{model: model, context: context} do
      tokens1 = [%{"token" => "Hello", "logprob" => -0.5}]
      tokens2 = [%{"token" => " world", "logprob" => -0.3}]

      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.meta(%{logprobs: tokens1}),
        StreamChunk.text(" world"),
        StreamChunk.meta(%{logprobs: tokens2})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      assert response.provider_meta[:logprobs] == tokens1 ++ tokens2
    end

    test "omits logprobs key from provider_meta when no logprobs chunks", %{
      model: model,
      context: context
    } do
      chunks = [StreamChunk.text("Hello world")]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{}, model: model, context: context)

      refute Map.has_key?(response.provider_meta, :logprobs)
    end

    test "merges logprobs into existing provider_meta", %{model: model, context: context} do
      tokens = [%{"token" => "Hi", "logprob" => -0.1}]

      chunks = [
        StreamChunk.text("Hi"),
        StreamChunk.meta(%{logprobs: tokens})
      ]

      {:ok, response} =
        ResponseBuilder.build_response(chunks, %{provider_meta: %{model_version: "gpt-4-0125"}},
          model: model,
          context: context
        )

      assert response.provider_meta[:logprobs] == tokens
      assert response.provider_meta[:model_version] == "gpt-4-0125"
    end
  end

  describe "default_decode_stream_event/2 logprobs" do
    setup :openai_response

    test "emits meta chunk with logprobs when choice has logprobs content", %{model: model} do
      tokens = [
        %{"token" => "Hello", "logprob" => -0.5, "bytes" => [72]},
        %{"token" => " world", "logprob" => -0.3, "bytes" => [32]}
      ]

      delta = %{"content" => "Hello world"}

      assert [
               %StreamChunk{type: :content, text: "Hello world"},
               %StreamChunk{type: :meta, metadata: %{logprobs: ^tokens}}
             ] = decode_choice(model, delta, %{"logprobs" => %{"content" => tokens}})
    end

    test "does not emit logprobs meta chunk when logprobs is nil", %{model: model} do
      assert decode_choice(model, %{"content" => "Hello"}, %{"logprobs" => nil}) ==
               [%StreamChunk{type: :content, text: "Hello"}]
    end

    test "does not emit logprobs meta chunk when logprobs content is empty list", %{model: model} do
      assert decode_choice(model, %{"content" => "Hello"}, %{"logprobs" => %{"content" => []}}) ==
               [%StreamChunk{type: :content, text: "Hello"}]
    end
  end

  describe "default_decode_response/2" do
    test "retains the error body, status and retry delay without other headers" do
      body = %{"error" => %{"message" => "slow down"}}
      headers = [{"Retry-After", "3"}, {"x-private", "omit"}]
      response = Helpers.http_response(429, body, headers)

      assert {:error, %ReqLLM.Error.API.Response{} = error} =
               Defaults.default_decode_response(Helpers.http_request(operation: :chat), response)

      assert error.status == 429
      assert error.reason == "OpenAI API error"
      assert error.response_body == body
      assert error.headers == [{"retry-after", "3"}]
    end

    test "extracts only valid JSON text when a response schema is set" do
      request =
        Helpers.http_request(
          operation: :object,
          model: %LLMDB.Model{provider: :openai, id: "gpt-4"},
          private: %{
            options: [
              provider_options: [response_format: %{"type" => "json_schema"}],
              json_repair: false
            ]
          }
        )

      for {content, expected} <- [
            {~s({"n":3}), %{"n" => 3}},
            {"invalid", nil},
            {[
               %{
                 "type" => "image_url",
                 "image_url" => %{"url" => "https://example.invalid/pic.png"}
               }
             ], nil}
          ] do
        choice = %{"message" => %{"content" => content}, "finish_reason" => "length"}
        response = Helpers.http_response(200, %{"choices" => [choice]})
        assert {:ok, result} = Defaults.default_decode_response(request, response)
        assert result.model == "gpt-4"
        assert result.finish_reason == :length
        assert result.object == expected
      end
    end

    test "handles unknown provider prefix in model string without atomizing" do
      req =
        Helpers.http_request(
          options: %{
            operation: :chat,
            model: "unknown_provider:model-1",
            context: %Context{messages: []}
          }
        )

      resp =
        Helpers.http_response(200, %{
          "id" => "chatcmpl-unknown",
          "model" => "unknown_provider:model-1",
          "choices" => [
            %{
              "message" => %{"role" => "assistant", "content" => "Hello"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })

      assert {:ok, %ReqLLM.Response{} = response} = Defaults.default_decode_response(req, resp)
      assert response.model == "unknown_provider:model-1"
      assert response.finish_reason == :stop
    end

    test "normalizes non-object tool arguments in non-streaming responses" do
      req =
        Helpers.http_request(
          options: %{
            operation: :chat,
            model: "groq:llama-3.1-8b-instant",
            context: %Context{messages: []}
          }
        )

      resp =
        Helpers.http_response(200, %{
          "id" => "chatcmpl-tool-scalar",
          "model" => "groq:llama-3.1-8b-instant",
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "tool_calls" => [
                  %{
                    "id" => "call_scalar",
                    "type" => "function",
                    "function" => %{
                      "name" => "agent.build_workflow",
                      "arguments" => ~s("draft")
                    }
                  }
                ]
              },
              "finish_reason" => "tool_calls"
            }
          ],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        })

      assert {:ok, %ReqLLM.Response{} = response} = Defaults.default_decode_response(req, resp)
      [tool_call] = response.message.tool_calls

      assert Jason.decode!(tool_call.function.arguments) == %{}
      assert response.finish_reason == :tool_calls
      assert response.message.metadata == %{}
    end
  end

  defp encode_message(message, model \\ "gpt-4") do
    context = %Context{messages: [message]}
    assert %{messages: [encoded]} = Defaults.encode_context_to_openai_format(context, model)
    assert encoded.role == Atom.to_string(message.role)
    encoded
  end

  defp patient_result do
    Context.tool_result("call_1", "identify_patient", %{found: false, patients: []})
  end

  defp openai_response(_) do
    %{model: %LLMDB.Model{provider: :openai, id: "gpt-4"}, context: %Context{messages: []}}
  end

  defp decode_choice(model, delta, fields \\ %{}) do
    choice = Map.put(fields, "delta", delta)
    Defaults.default_decode_stream_event(%{data: %{"choices" => [choice]}}, model)
  end

  defp decode_usage(model, usage) do
    assert {:ok, response} =
             Defaults.decode_response_body_openai_format(%{"usage" => usage}, model)

    event = %{data: %{"choices" => [], "usage" => usage}}

    assert [%StreamChunk{type: :meta, metadata: meta}] =
             Defaults.default_decode_stream_event(event, model)

    assert meta.terminal? == true
    assert response.usage == meta.usage
    response.usage
  end

  defp tool_call_response(arguments) do
    %{
      "id" => "chatcmpl-tool-arguments",
      "choices" => [
        %{
          "message" => %{
            "tool_calls" => [
              %{
                "id" => "call_arguments",
                "type" => "function",
                "function" => %{"name" => "get_weather", "arguments" => arguments}
              }
            ]
          },
          "finish_reason" => "tool_calls"
        }
      ]
    }
  end

  test "default transcription requests preserve the binary, media type and multipart filename" do
    model = %{id: "whisper-1", provider: :openai}

    for {media, extension} <- [
          {"audio/mpeg", "mp3"},
          {"audio/mp4", "mp4"},
          {"audio/wav", "wav"},
          {"audio/webm", "webm"},
          {"audio/ogg", "ogg"},
          {"audio/flac", "flac"},
          {"audio/opus", "opus"},
          {"audio/unknown", "mp3"}
        ] do
      assert {:ok, request} =
               Defaults.prepare_transcription_request(ReqLLM.Providers.OpenAI, model, <<1, 2>>,
                 api_key: "demo",
                 media_type: media
               )

      assert request.url =~ "/audio/transcriptions"
      assert ReqLLM.HTTP.Request.get_header(request, "authorization") == "Bearer demo"
      {<<1, 2>>, opts} = request.options.form_multipart[:file]
      assert opts[:filename] == "audio." <> extension
      assert opts[:content_type] == media
      assert request.options.form_multipart[:response_format] == "verbose_json"
    end
  end
end

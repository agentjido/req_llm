defmodule ReqLLM.Provider.DefaultsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.Defaults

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

  describe "Finch options" do
    test "builds current Req options for the application pool and timeout" do
      merged = Defaults.merge_finch_options([], pool_timeout: 30_000)

      assert merged[:finch][:name] == ReqLLM.Application.finch_name()
      assert merged[:finch][:pool_timeout] == 30_000
    end

    test "merges caller Finch options with request defaults" do
      request_options = [finch: [name: MyApp.CustomFinch, pool_tag: :bulk], retry: false]

      merged = Defaults.merge_finch_options(request_options, pool_timeout: 30_000)

      assert merged[:finch][:name] == MyApp.CustomFinch
      assert merged[:finch][:pool_tag] == :bulk
      assert merged[:finch][:pool_timeout] == 30_000
      assert merged[:retry] == false
    end

    test "lets caller Finch options override request defaults" do
      request_options = [finch: [name: MyApp.CustomFinch, pool_timeout: 60_000]]

      merged = Defaults.merge_finch_options(request_options, pool_timeout: 30_000)

      assert merged[:finch][:pool_timeout] == 60_000
    end

    test "does not add a pool name to dynamic Finch pool options" do
      request_options = [finch: [conn_max_idle_time: 10_000]]

      merged = Defaults.merge_finch_options(request_options, pool_timeout: 30_000)

      refute Keyword.has_key?(merged[:finch], :name)
      assert merged[:finch][:conn_max_idle_time] == 10_000
      assert merged[:finch][:pool_timeout] == 30_000
    end

    test "normalizes a legacy pool name" do
      request = Req.new() |> Req.Request.merge_options(finch: MyApp.CustomFinch)

      assert Defaults.finch_option(request) == [finch: [name: MyApp.CustomFinch]]
    end

    test "preserves current Finch options and merges overrides" do
      request =
        Req.new()
        |> Req.Request.merge_options(finch: [name: MyApp.CustomFinch, pool_tag: :bulk])

      assert Defaults.finch_option(request, pool_timeout: 30_000) ==
               [
                 finch: [
                   name: MyApp.CustomFinch,
                   pool_tag: :bulk,
                   pool_timeout: 30_000
                 ]
               ]
    end
  end

  describe "default_build_body/1 embeddings" do
    test "includes dimensions from canonical embedding options" do
      request = %Req.Request{
        options: %{
          operation: :embedding,
          model: "embedding-model",
          text: "Follow the white rabbit.",
          dimensions: 32
        }
      }

      assert Defaults.default_build_body(request) == %{
               model: "embedding-model",
               input: "Follow the white rabbit.",
               dimensions: 32
             }
    end

    test "keeps provider-specific dimensions precedence" do
      request = %Req.Request{
        options: %{
          operation: :embedding,
          model: "embedding-model",
          text: "Follow the white rabbit.",
          dimensions: 32,
          provider_options: [dimensions: 64]
        }
      }

      assert Defaults.default_build_body(request).dimensions == 64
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
        # Simple string content
        {%Message{role: :user, content: "Hello"}, "Hello"},
        # Single text part flattens to string
        {%Message{role: :user, content: [%ContentPart{type: :text, text: "Hello"}]}, "Hello"},
        # Multiple text parts stay as array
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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages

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
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages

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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-5.6")

      [encoded_message] = result.messages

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
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
      [image_block] = encoded_message.content

      assert image_block.type == "image_url"
      assert image_block.cache_control == %{type: "ephemeral"}
      assert image_block.image_url.url =~ "data:image/png;base64,"
    end

    test "preserves cache_control metadata in image_url content blocks" do
      image_url_with_cache =
        ContentPart.image_url(
          "https://example.com/image.png",
          %{cache_control: %{type: "ephemeral"}}
        )

      message = %Message{role: :user, content: [image_url_with_cache]}
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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
      context = %Context{messages: [message]}

      result = Defaults.encode_context_to_openai_format(context, "gpt-4")
      [encoded_message] = result.messages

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
      context = %Context{messages: [message]}

      result = Defaults.encode_context_to_openai_format(context, "gpt-4")
      [encoded_message] = result.messages
      [image_block] = encoded_message.content

      assert image_block == %{
               type: "image_url",
               image_url: %{url: "https://example.com/image.png", detail: "high"}
             }
    end

    test "preserves OpenAI image detail inside inline image payload" do
      image = ContentPart.image(<<1, 2, 3>>, "image/png", %{detail: "high"})
      message = %Message{role: :user, content: [image]}
      context = %Context{messages: [message]}

      result = Defaults.encode_context_to_openai_format(context, "gpt-4")
      [encoded_message] = result.messages
      [image_block] = encoded_message.content

      assert image_block == %{
               type: "image_url",
               image_url: %{url: "data:image/png;base64,AQID", detail: "high"}
             }
    end

    test "encodes file id content parts to OpenAI file blocks" do
      file = ContentPart.file_id("file_123")
      message = %Message{role: :user, content: [file]}
      context = %Context{messages: [message]}

      result = Defaults.encode_context_to_openai_format(context, "gpt-4")
      [encoded_message] = result.messages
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
      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages

      refute Map.has_key?(encoded_message, :reasoning_details)
    end

    test "does not include reasoning_details key when empty list" do
      message = %Message{
        role: :assistant,
        content: [%ContentPart{type: :text, text: "Hello"}],
        reasoning_details: []
      }

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages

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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
      # :thinking part stripped, single text part flattened to string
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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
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

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
      # All parts filtered → empty array collapsed to ""
      assert encoded_message.content == ""
      # Tool calls still present
      assert length(encoded_message.tool_calls) == 1
      # reasoning_content emitted for assistant
      assert encoded_message.reasoning_content == "Internal chain-of-thought"
    end

    test "collapses empty content list to empty string" do
      message = %Message{role: :assistant, content: []}

      context = %Context{messages: [message]}
      result = Defaults.encode_context_to_openai_format(context, "gpt-4")

      [encoded_message] = result.messages
      assert encoded_message.content == ""
    end

    test "leaves message metadata out of a tool result built from a map" do
      tool_message =
        Context.tool_result("call_1", "identify_patient", %{found: false, patients: []})

      result =
        Defaults.encode_context_to_openai_format(%Context{messages: [tool_message]}, "gpt-4")

      [encoded_message] = result.messages
      refute Map.has_key?(encoded_message, :metadata)
      assert encoded_message.name == "identify_patient"
      assert Jason.decode!(encoded_message.content) == %{"found" => false, "patients" => []}
      assert ReqLLM.ToolResult.output_from_message(tool_message) == %{found: false, patients: []}
    end

    test "keeps message metadata when include_metadata? is true" do
      tool_message =
        Context.tool_result("call_1", "identify_patient", %{found: false, patients: []})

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

  describe "default_build_body/1 tool results" do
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
          Context.tool_result("call_1", "identify_patient", %{found: false, patients: []})
        ])

      request = %Req.Request{
        options: %{operation: :chat, model: "gpt-4o", context: context, stream: false}
      }

      body = request |> Defaults.default_build_body() |> Jason.encode!() |> Jason.decode!()

      refute Enum.any?(body["messages"], &Map.has_key?(&1, "metadata"))

      assert %{
               "role" => "tool",
               "tool_call_id" => "call_1",
               "name" => "identify_patient",
               "content" => content
             } = List.last(body["messages"])

      assert Jason.decode!(content) == %{"found" => false, "patients" => []}
    end
  end

  describe "decode_response_body_openai_format/2" do
    setup do
      %{model: %LLMDB.Model{provider: :openai, id: "gpt-4"}}
    end

    test "decodes responses correctly", %{model: model} do
      test_cases = [
        # Basic text response
        {%{
           "id" => "chatcmpl-123",
           "model" => "gpt-4",
           "choices" => [
             %{"message" => %{"content" => "Hello there!"}, "finish_reason" => "stop"}
           ],
           "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
         },
         fn result ->
           assert result.id == "chatcmpl-123"
           assert result.finish_reason == :stop

           assert result.usage == %{
                    input_tokens: 10,
                    output_tokens: 5,
                    total_tokens: 15,
                    reasoning_tokens: 0,
                    cached_tokens: 0,
                    usage_reported: %{
                      input: true,
                      output: true,
                      cache_read: false,
                      cache_write: false
                    }
                  }

           assert result.message.content == [%ContentPart{type: :text, text: "Hello there!"}]
         end},

        # Tool call response
        {%{
           "id" => "chatcmpl-456",
           "choices" => [
             %{
               "message" => %{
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
               },
               "finish_reason" => "tool_calls"
             }
           ]
         },
         fn result ->
           assert result.finish_reason == :tool_calls
           assert [tool_call] = result.message.tool_calls
           assert tool_call.function.name == "get_weather"
           assert Jason.decode!(tool_call.function.arguments) == %{"city" => "New York"}
           assert tool_call.id == "call_123"
         end},

        # Missing fields handled gracefully
        {%{"choices" => [%{"message" => %{"content" => "Hello"}}]},
         fn result ->
           assert result.id == "unknown"
           assert result.model == "gpt-4"

           assert result.usage == %{
                    input_tokens: 0,
                    output_tokens: 0,
                    total_tokens: 0,
                    reasoning_tokens: 0,
                    cached_tokens: 0,
                    usage_reported: %{input: false, output: false}
                  }

           assert result.finish_reason == nil
         end}
      ]

      for {response_data, assertion_fn} <- test_cases do
        {:ok, result} = Defaults.decode_response_body_openai_format(response_data, model)
        assertion_fn.(result)
      end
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
            {Map.put(usage, "prompt_cache_hit_tokens", 0), 0},
            {Map.put(usage, "prompt_cache_hit_tokens", "15"), 15},
            {Map.put(usage, "prompt_tokens_details", %{"cached_tokens" => 0}), 0}
          ] do
        {:ok, response} =
          Defaults.decode_response_body_openai_format(%{"usage" => reported}, model)

        [chunk] =
          Defaults.default_decode_stream_event(
            %{data: %{"choices" => [], "usage" => reported}},
            model
          )

        for parsed <- [response.usage, chunk.metadata.usage] do
          assert parsed.cached_tokens == expected
          assert parsed.input_tokens == 100
          assert parsed.usage_reported.cache_read
          refute parsed.usage_reported.cache_write
          assert ReqLLM.Usage.normalize(parsed).usage_reported.cache_read
        end
      end
    end

    test "reports whether the usage held the cache counts", %{model: model} do
      counts = %{"prompt_tokens" => 100, "completion_tokens" => 10}

      for {details, read, write} <- [
            {%{"cached_tokens" => 40, "cache_write_tokens" => 20}, true, true},
            {%{"cached_tokens" => 0, "cache_write_tokens" => 0}, true, true},
            {%{"cached_tokens" => 0}, true, false},
            {nil, false, false}
          ] do
        usage = if details, do: Map.put(counts, "prompt_tokens_details", details), else: counts

        {:ok, response} =
          Defaults.decode_response_body_openai_format(%{"usage" => usage}, model)

        [chunk] =
          Defaults.default_decode_stream_event(
            %{data: %{"choices" => [], "usage" => usage}},
            model
          )

        expected = %{input: true, output: true, cache_read: read, cache_write: write}
        assert response.usage.usage_reported == expected
        assert chunk.metadata.usage.usage_reported == expected
        assert ReqLLM.Usage.normalize(response.usage).usage_reported == expected
      end

      # A response with no usage object leaves the cache facts out.
      {:ok, response} =
        Defaults.decode_response_body_openai_format(%{"choices" => []}, model)

      assert response.usage.usage_reported == %{input: false, output: false}
    end

    test "keeps partial token usage in buffered and streamed responses", %{model: model} do
      no_cache = %{cache_read: false, cache_write: false}

      for {usage, input, output, reported} <- [
            {%{"prompt_tokens" => 7}, 7, 0, %{input: true, output: false}},
            {%{"completion_tokens" => 3}, 0, 3, %{input: false, output: true}},
            {%{"prompt_tokens" => nil, "completion_tokens" => 3, "total_tokens" => 3}, 0, 3,
             %{input: false, output: true}},
            {%{"prompt_tokens" => "7", "completion_tokens" => "3"}, 7, 3,
             %{input: true, output: true}}
          ] do
        reported = Map.merge(reported, no_cache)

        {:ok, response} =
          Defaults.decode_response_body_openai_format(%{"usage" => usage}, model)

        [chunk] =
          Defaults.default_decode_stream_event(
            %{data: %{"choices" => [], "usage" => usage}},
            model
          )

        assert response.usage == chunk.metadata.usage
        assert response.usage.input_tokens == input
        assert response.usage.output_tokens == output
        assert response.usage.total_tokens == input + output
        assert ReqLLM.Usage.normalize(response.usage).usage_reported == reported
      end
    end

    test "keeps tool-use input tokens in buffered and streamed responses", %{model: model} do
      usage = %{
        "prompt_tokens" => 31,
        "completion_tokens" => 150,
        "tool_use_input_tokens" => "73",
        "total_tokens" => 254
      }

      {:ok, response} =
        Defaults.decode_response_body_openai_format(%{"usage" => usage}, model)

      [chunk] =
        Defaults.default_decode_stream_event(
          %{data: %{"choices" => [], "usage" => usage}},
          model
        )

      assert response.usage == chunk.metadata.usage
      assert response.usage.tool_use_input_tokens == 73
      refute Map.has_key?(response.usage, "tool_use_input_tokens")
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
        {:ok, response} =
          Defaults.decode_response_body_openai_format(%{"usage" => usage}, model)

        [chunk] =
          Defaults.default_decode_stream_event(
            %{data: %{"choices" => [], "usage" => usage}},
            model
          )

        assert response.usage == chunk.metadata.usage
        normalized = ReqLLM.Usage.normalize(response.usage)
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

      {:ok, response} = Defaults.decode_response_body_openai_format(%{"usage" => usage}, model)
      normalized = ReqLLM.Usage.normalize(response.usage)

      assert normalized.input_tokens == false
      assert normalized.output_tokens == 3
      assert normalized.billing_usage_complete == false
      assert response.usage["cost"] == 0.25
      assert response.usage["cache_storage_token_hours"] == 10
      refute Map.has_key?(response.usage, "usage_reported")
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
      # Mistral API omits the "type" field in tool_calls, unlike OpenAI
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
                  # Note: NO "type" => "function" field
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

  describe "default_decode_response/1" do
    test "handles unknown provider prefix in model string without atomizing" do
      req =
        Req.new()
        |> Map.update!(:options, fn opts ->
          Map.merge(opts, %{
            operation: :chat,
            model: "unknown_provider:model-1",
            context: %Context{messages: []}
          })
        end)

      resp = %Req.Response{
        status: 200,
        body: %{
          "id" => "chatcmpl-unknown",
          "model" => "unknown_provider:model-1",
          "choices" => [
            %{
              "message" => %{"role" => "assistant", "content" => "Hello"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
        }
      }

      {returned_req, returned_resp} = Defaults.default_decode_response({req, resp})

      assert returned_req == req
      assert %ReqLLM.Response{} = returned_resp.body
      assert returned_resp.body.model == "unknown_provider:model-1"
      assert returned_resp.body.finish_reason == :stop
    end

    test "normalizes non-object tool arguments in non-streaming responses" do
      req =
        Req.new()
        |> Map.update!(:options, fn opts ->
          Map.merge(opts, %{
            operation: :chat,
            model: "groq:llama-3.1-8b-instant",
            context: %Context{messages: []}
          })
        end)

      resp = %Req.Response{
        status: 200,
        body: %{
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
        }
      }

      {_returned_req, returned_resp} = Defaults.default_decode_response({req, resp})
      [tool_call] = returned_resp.body.message.tool_calls

      assert Jason.decode!(tool_call.function.arguments) == %{}
      assert returned_resp.body.finish_reason == :tool_calls
      assert returned_resp.body.message.metadata == %{}
    end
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
end

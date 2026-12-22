defmodule ReqLLM.Provider.DefaultsStreamingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Defaults.ResponseBuilder
  alias ReqLLM.StreamChunk

  describe "default_decode_stream_event/2" do
    setup do
      %{model: %LLMDB.Model{provider: :openai, id: "gpt-4"}}
    end

    test "decodes streaming events correctly", %{model: model} do
      # Content delta
      content_event = %{data: %{"choices" => [%{"delta" => %{"content" => "Hello"}}]}}

      assert Defaults.default_decode_stream_event(content_event, model) == [
               %StreamChunk{type: :content, text: "Hello"}
             ]

      # Tool call delta with valid JSON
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
      # Mistral API omits the "type" field in streaming tool_calls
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
                    # Note: NO "type" => "function" field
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

      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "reasoning_details" => reasoning_details
              }
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert [%StreamChunk{type: :meta, metadata: meta}] = chunks
      assert [%ReasoningDetails{}, %ReasoningDetails{}] = meta.reasoning_details
      assert Enum.map(meta.reasoning_details, & &1.provider_data) == reasoning_details
      assert Enum.map(meta.reasoning_details, & &1.provider) == [:openai, :openai]
    end

    test "emits reasoning_details alongside content chunks", %{model: model} do
      reasoning_details = [%{"type" => "thought", "signature" => "xyz789"}]

      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "content" => "Hello world",
                "reasoning_details" => reasoning_details
              }
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert length(chunks) == 2

      content_chunk = Enum.find(chunks, &(&1.type == :content))
      assert content_chunk.text == "Hello world"

      meta_chunk = Enum.find(chunks, &(&1.type == :meta))
      assert [%ReasoningDetails{} = detail] = meta_chunk.metadata.reasoning_details
      assert detail.provider_data == %{"type" => "thought"}
      assert detail.signature == "xyz789"
      assert detail.provider == :openai
    end

    test "does not emit reasoning_details meta when list is empty", %{model: model} do
      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "content" => "Hello",
                "reasoning_details" => []
              }
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert [%StreamChunk{type: :content, text: "Hello"}] = chunks
    end

    test "does not emit reasoning_details meta when key is missing", %{model: model} do
      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "content" => "Hello"
              }
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert [%StreamChunk{type: :content, text: "Hello"}] = chunks
    end

    test "reasoning_details included with finish_reason meta", %{model: model} do
      reasoning_details = [%{"type" => "thought", "data" => "final"}]

      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{
                "reasoning_details" => reasoning_details
              },
              "finish_reason" => "stop"
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert length(chunks) == 2

      reasoning_chunk = Enum.find(chunks, &Map.has_key?(&1.metadata, :reasoning_details))
      assert [%ReasoningDetails{} = detail] = reasoning_chunk.metadata.reasoning_details
      assert detail.provider_data == %{"type" => "thought", "data" => "final"}
      assert detail.provider == :openai

      finish_chunk = Enum.find(chunks, &Map.has_key?(&1.metadata, :finish_reason))
      assert finish_chunk.metadata.finish_reason == :stop
      refute Map.get(finish_chunk.metadata, :terminal?)
    end

    test "finish_reason chunk is not terminal - a usage chunk may still follow", %{model: model} do
      event = %{
        data: %{
          "choices" => [%{"delta" => %{}, "finish_reason" => "tool_calls"}]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      finish_chunk = Enum.find(chunks, &Map.has_key?(&1.metadata, :finish_reason))
      assert finish_chunk.metadata.finish_reason == :tool_calls
      refute Map.get(finish_chunk.metadata, :terminal?)

      usage_event = %{
        data: %{
          "choices" => [],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15}
        }
      }

      assert [usage_chunk] = Defaults.default_decode_stream_event(usage_event, model)
      assert usage_chunk.metadata.terminal? == true
    end

    test "emits terminal error chunk for SSE error event with nested message", %{model: model} do
      # OpenAI-compatible providers (LMStudio, OpenRouter on overflow, Ollama, vLLM)
      # return errors mid-stream as `data: {"error": {"message": "..."}}`. Without
      # an explicit clause these were silently dropped, leaving downstream code
      # with a finish_reason of `:incomplete` and no diagnostic.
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
      # Some OpenAI-compatible providers send `data: {"error": "message"}` directly
      # without the nested `message` key. Tolerate that variant too.
      error_event = %{data: %{"error" => "rate limit exceeded"}}

      assert [chunk] = Defaults.default_decode_stream_event(error_event, model)
      assert chunk.type == :meta
      assert chunk.metadata.finish_reason == :error
      assert chunk.metadata.error == "rate limit exceeded"
      assert chunk.metadata.terminal? == true
    end

    test "error event takes precedence over choices in same payload", %{model: model} do
      # Defensive: even if a malformed payload contains both `error` and `choices`,
      # the error must win because `error` is terminal by definition.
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
      # Guard regression: the new clause must require `message` to be a binary.
      # A non-string `message` (rare but possible from malformed providers) should
      # fall through to the regular `is_map(data)` clause, which returns [].
      weird_event = %{data: %{"error" => %{"message" => %{"nested" => "thing"}}}}

      assert Defaults.default_decode_stream_event(weird_event, model) == []
    end
  end

  describe "ResponseBuilder reasoning_details accumulation" do
    setup do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4"}
      context = %Context{messages: []}
      %{model: model, context: context}
    end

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
    setup do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4"}
      context = %Context{messages: []}
      %{model: model, context: context}
    end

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
    setup do
      %{model: %LLMDB.Model{provider: :openai, id: "gpt-4"}}
    end

    test "emits meta chunk with logprobs when choice has logprobs content", %{model: model} do
      tokens = [
        %{"token" => "Hello", "logprob" => -0.5, "bytes" => [72]},
        %{"token" => " world", "logprob" => -0.3, "bytes" => [32]}
      ]

      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{"content" => "Hello world"},
              "logprobs" => %{"content" => tokens}
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      content_chunk = Enum.find(chunks, &(&1.type == :content))
      assert content_chunk.text == "Hello world"

      logprobs_chunk =
        Enum.find(chunks, fn c -> c.type == :meta and Map.has_key?(c.metadata, :logprobs) end)

      assert logprobs_chunk != nil
      assert logprobs_chunk.metadata.logprobs == tokens
    end

    test "does not emit logprobs meta chunk when logprobs is nil", %{model: model} do
      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{"content" => "Hello"},
              "logprobs" => nil
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert Enum.any?(chunks, &(&1.type == :content))

      refute Enum.any?(chunks, fn c -> c.type == :meta and Map.has_key?(c.metadata, :logprobs) end)
    end

    test "does not emit logprobs meta chunk when logprobs key is absent", %{model: model} do
      event = %{
        data: %{
          "choices" => [
            %{"delta" => %{"content" => "Hello"}}
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      assert [%StreamChunk{type: :content, text: "Hello"}] = chunks
    end

    test "does not emit logprobs meta chunk when logprobs content is empty list", %{model: model} do
      event = %{
        data: %{
          "choices" => [
            %{
              "delta" => %{"content" => "Hello"},
              "logprobs" => %{"content" => []}
            }
          ]
        }
      }

      chunks = Defaults.default_decode_stream_event(event, model)

      refute Enum.any?(chunks, fn c -> c.type == :meta and Map.has_key?(c.metadata, :logprobs) end)
    end
  end
end

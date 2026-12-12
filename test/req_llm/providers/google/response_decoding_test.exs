defmodule ReqLLM.Providers.Google.ResponseDecodingTest do
  @moduledoc """
  Google response decoding and usage normalization.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Google, async: true

  alias ReqLLM.Providers.Google

  describe "response decoding" do
    test "grounding keeps source order and distinguishes missing titles from null titles" do
      metadata = %{
        "groundingChunks" => [
          %{"web" => %{"uri" => "a", "extra" => true}},
          %{"web" => %{"title" => "No URL"}},
          nil,
          %{"web" => %{"uri" => "b", "title" => nil}}
        ]
      }

      body = %{"candidates" => [%{"groundingMetadata" => metadata}]}

      assert Google.ResponseDecoder.extract_grounding_metadata(body) == %{
               "grounding_metadata" => metadata,
               "sources" => [%{"uri" => "a"}, %{"uri" => "b", "title" => nil}]
             }
    end

    test "decode_response handles non-streaming responses" do
      google_response = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [%{"text" => "Hello there! How can I help you today?"}],
              "role" => "model"
            },
            "finishReason" => "STOP",
            "safetyRatings" => []
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 15,
          "totalTokenCount" => 25
        }
      }

      mock_resp = http_response(200, google_response)

      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      mock_req = http_request(private: %{model: model, context: context, operation: :chat})

      assert {:ok, %ReqLLM.Response{} = response} = Google.decode_response(mock_req, mock_resp)
      assert is_binary(response.id)
      assert response.model == model.id
      assert response.stream? == false

      assert response.message.role == :assistant
      text = ReqLLM.Response.text(response)
      assert text == "Hello there! How can I help you today?"
      assert response.finish_reason == :stop

      assert response.usage.input_tokens == 10
      assert response.usage.output_tokens == 15
      assert response.usage.total_tokens == 25

      assert length(response.context.messages) == 3
      assert List.last(response.context.messages).role == :assistant
    end

    test "decode_response extracts cached token counts" do
      google_response = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [%{"text" => "Response using cached context"}],
              "role" => "model"
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 1500,
          "candidatesTokenCount" => 50,
          "totalTokenCount" => 1550,
          "cachedContentTokenCount" => 1200
        }
      }

      mock_resp = http_response(200, google_response)

      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")
      context = context_fixture()

      mock_req = http_request(private: %{model: model, context: context, operation: :chat})

      assert {:ok, %ReqLLM.Response{} = response} = Google.decode_response(mock_req, mock_resp)

      assert response.usage.cached_tokens == 1200
      assert response.usage.input_tokens == 1500
      assert response.usage.output_tokens == 50
      assert response.usage.total_tokens == 1550
    end

    test "decode_response includes thought tokens in output usage" do
      google_response = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [%{"text" => "The answer is 42."}],
              "role" => "model"
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 15,
          "thoughtsTokenCount" => 5,
          "totalTokenCount" => 30
        }
      }

      mock_resp = http_response(200, google_response)

      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")
      context = context_fixture()

      mock_req = http_request(private: %{model: model, context: context, operation: :chat})

      assert {:ok, %ReqLLM.Response{} = response} = Google.decode_response(mock_req, mock_resp)
      assert response.usage.input_tokens == 10
      assert response.usage.output_tokens == 20
      assert response.usage.total_tokens == 30
      assert response.usage.reasoning_tokens == 5
    end

    test "decode_response derives usage from partial usageMetadata" do
      google_response = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [%{"text" => "The answer is 42."}],
              "role" => "model"
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "candidatesTokenCount" => 486,
          "thoughtsTokenCount" => 4297,
          "serviceTier" => "standard"
        }
      }

      mock_resp = http_response(200, google_response)

      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")
      context = context_fixture()

      mock_req = http_request(private: %{model: model, context: context, operation: :chat})

      assert {:ok, %ReqLLM.Response{} = response} = Google.decode_response(mock_req, mock_resp)
      assert response.usage.input_tokens == 0
      assert response.usage.output_tokens == 4783
      assert response.usage.total_tokens == 4783
      assert response.usage.reasoning_tokens == 4297
    end

    test "decode_response derives prompt tokens from usage detail entries" do
      google_response = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [%{"text" => ~s({"summary":"ok"})}],
              "role" => "model"
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokensDetails" => [
            %{"modality" => "TEXT", "tokenCount" => 12},
            %{"modality" => "IMAGE", "tokenCount" => 5}
          ],
          "candidatesTokenCount" => 3,
          "thoughtsTokenCount" => 2
        }
      }

      mock_resp = http_response(200, google_response)

      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")
      context = context_fixture()

      mock_req = http_request(private: %{model: model, context: context, operation: :object})

      assert {:ok, %ReqLLM.Response{} = response} = Google.decode_response(mock_req, mock_resp)
      assert response.object == %{"summary" => "ok"}
      assert response.usage.input_tokens == 17
      assert response.usage.output_tokens == 5
      assert response.usage.total_tokens == 22
      assert response.usage.reasoning_tokens == 2
    end

    test "decode_response preserves tool calls" do
      google_response = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{
                  "functionCall" => %{
                    "name" => "demo_tool",
                    "args" => %{"payload" => "value"},
                    "id" => "call-1"
                  }
                }
              ],
              "role" => "model"
            },
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 12,
          "candidatesTokenCount" => 3,
          "totalTokenCount" => 15
        }
      }

      mock_resp = http_response(200, google_response)
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()

      mock_req = http_request(private: %{model: model, context: context, operation: :chat})

      assert {:ok, %ReqLLM.Response{} = response} = Google.decode_response(mock_req, mock_resp)

      assert [tool_call] = ReqLLM.Response.tool_calls(response)
      assert tool_call.function.name == "demo_tool"
      assert tool_call.id == "call-1"
      assert ReqLLM.Response.finish_reason(response) == :tool_calls
    end

    test "decode_stream_event and ResponseBuilder assemble streaming responses" do
      stream_events = [
        %{data: %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "Hello"}]}}]}},
        %{data: %{"candidates" => [%{"content" => %{"parts" => [%{"text" => " world"}]}}]}},
        %{data: %{"candidates" => [%{"finishReason" => "STOP"}]}}
      ]

      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      context = context_fixture()
      chunks = Enum.flat_map(stream_events, &Google.decode_stream_event(&1, model))

      assert {:ok, %ReqLLM.Response{} = response} =
               ReqLLM.Providers.Google.ResponseBuilder.build_response(
                 chunks,
                 %{finish_reason: :stop},
                 context: context,
                 model: model
               )

      assert response.model == model.id
      assert ReqLLM.Response.text(response) == "Hello world"
      assert response.finish_reason == :stop
      assert length(response.context.messages) == 3
    end

    test "decode_response for embedding returns normalized OpenAI format" do
      embedding_response = %{
        "embedding" => %{
          "values" => [0.1, -0.2, 0.3, 0.4, -0.5]
        },
        "usageMetadata" => %{
          "promptTokenCount" => 2,
          "totalTokenCount" => 2
        }
      }

      mock_resp = http_response(200, embedding_response)

      mock_req =
        http_request(
          private: %{operation: :embedding},
          options: %{model: "gemini-embedding-001"}
        )

      assert {:ok, decoded} = Google.decode_response(mock_req, mock_resp)

      assert decoded == %{
               "data" => [%{"index" => 0, "embedding" => [0.1, -0.2, 0.3, 0.4, -0.5]}],
               "usageMetadata" => %{
                 "promptTokenCount" => 2,
                 "totalTokenCount" => 2
               }
             }
    end
  end

  describe "usage extraction" do
    test "extract_usage with valid usage data" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      body_with_usage = %{
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 20,
          "totalTokenCount" => 30
        }
      }

      {:ok, usage} = Google.extract_usage(body_with_usage, model)
      assert usage.input_tokens == 10
      assert usage.output_tokens == 20
      assert usage.total_tokens == 30
    end

    test "extract_usage exposes tool-use input tokens" do
      model = ReqLLM.model!("google:gemini-2.5-flash")

      body = %{
        "usageMetadata" => %{
          "promptTokenCount" => 31,
          "candidatesTokenCount" => 73,
          "thoughtsTokenCount" => 77,
          "toolUsePromptTokenCount" => 73,
          "totalTokenCount" => 254
        }
      }

      assert {:ok, usage} = Google.extract_usage(body, model)
      assert usage.input_tokens == 31
      assert usage.output_tokens == 150
      assert usage.tool_use_input_tokens == 73
      assert usage.total_tokens == 254
    end

    test "extract_usage excludes tool-use input from fallback output tokens" do
      model = ReqLLM.model!("google:gemini-2.5-flash")

      body = %{
        "usageMetadata" => %{
          "promptTokenCount" => 31,
          "toolUsePromptTokenCount" => 73,
          "totalTokenCount" => 254
        }
      }

      assert {:ok, usage} = Google.extract_usage(body, model)
      assert usage.input_tokens == 31
      assert usage.output_tokens == 150
      assert usage.tool_use_input_tokens == 73
      assert usage.total_tokens == 254
    end

    test "decode_response exposes tool-use input tokens" do
      model = ReqLLM.model!("google:gemini-2.5-flash")

      body = %{
        "candidates" => [
          %{
            "content" => %{"parts" => [%{"text" => "Grounded answer"}], "role" => "model"},
            "finishReason" => "STOP"
          }
        ],
        "usageMetadata" => %{
          "promptTokenCount" => 31,
          "candidatesTokenCount" => 73,
          "thoughtsTokenCount" => 77,
          "toolUsePromptTokenCount" => 73,
          "totalTokenCount" => 254
        }
      }

      request =
        http_request(private: %{model: model, context: context_fixture(), operation: :chat})

      assert {:ok, response} = Google.decode_response(request, http_response(200, body))

      usage = response.usage

      assert usage.input_tokens == 31
      assert usage.output_tokens == 150
      assert usage.tool_use_input_tokens == 73
      assert usage.total_tokens == 254
    end

    test "extract_usage with missing usage data" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")
      body_without_usage = %{"candidates" => []}

      {:error, :no_usage_found} = Google.extract_usage(body_without_usage, model)
    end

    test "extract_usage with invalid body type" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      {:error, :invalid_body} = Google.extract_usage("invalid", model)
      {:error, :invalid_body} = Google.extract_usage(nil, model)
      {:error, :invalid_body} = Google.extract_usage(123, model)
    end

    test "extract_usage with cached content tokens" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      body_with_cached_tokens = %{
        "usageMetadata" => %{
          "promptTokenCount" => 500,
          "candidatesTokenCount" => 200,
          "totalTokenCount" => 700,
          "cachedContentTokenCount" => 120
        }
      }

      {:ok, usage} = Google.extract_usage(body_with_cached_tokens, model)
      assert usage.input_tokens == 500
      assert usage.output_tokens == 200
      assert usage.total_tokens == 700
      assert usage.cached_tokens == 120
    end

    test "extract_usage without cached content tokens" do
      {:ok, model} = ReqLLM.model("google:gemini-1.5-flash")

      body_without_cached_tokens = %{
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 20,
          "totalTokenCount" => 30
        }
      }

      {:ok, usage} = Google.extract_usage(body_without_cached_tokens, model)
      assert usage.input_tokens == 10
      assert usage.output_tokens == 20
      assert usage.total_tokens == 30
      assert usage.cached_tokens == 0
    end

    test "extract_usage includes image usage when inline data is present" do
      model = %LLMDB.Model{provider: :google, id: "gemini-2.5-flash-image"}

      body_with_image = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{
                  "inlineData" => %{
                    "mimeType" => "image/png",
                    "data" => "AAA"
                  }
                }
              ]
            }
          }
        ]
      }

      {:ok, usage} = Google.extract_usage(body_with_image, model)
      assert usage.image_usage.generated.count == 1
    end

    test "extract_usage counts web searches when pricing unit is query" do
      model = %LLMDB.Model{
        id: "gemini-query-billed",
        provider: :google,
        pricing: %{
          components: [
            %{
              id: "tool.web_search",
              kind: "tool",
              tool: "web_search",
              unit: "query",
              per: 1000,
              rate: 14.0
            }
          ]
        }
      }

      body = %{
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 20,
          "totalTokenCount" => 30
        },
        "candidates" => [
          %{
            "groundingMetadata" => %{
              "webSearchQueries" => ["q1", "q2"]
            }
          }
        ]
      }

      {:ok, usage} = Google.extract_usage(body, model)
      assert usage[:tool_usage][:web_search][:count] == 2
      assert usage[:tool_usage][:web_search][:unit] == "query"
    end

    test "extract_usage defaults web search count to 1 when pricing unit is not query" do
      model = %LLMDB.Model{
        id: "gemini-2.5-flash",
        provider: :google,
        pricing: %{
          components: [
            %{
              id: "tool.web_search",
              kind: "tool",
              tool: "web_search",
              unit: "call",
              per: 1000,
              rate: 35.0
            }
          ]
        }
      }

      body = %{
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 20,
          "totalTokenCount" => 30
        },
        "candidates" => [
          %{
            "groundingMetadata" => %{
              "webSearchQueries" => ["q1", "q2"]
            }
          }
        ]
      }

      {:ok, usage} = Google.extract_usage(body, model)
      assert usage[:tool_usage][:web_search][:count] == 1
      assert usage[:tool_usage][:web_search][:unit] == "call"
    end

    test "extract_usage handles missing web search pricing component" do
      model = %LLMDB.Model{id: "gemini-no-pricing", provider: :google, pricing: nil}

      body = %{
        "usageMetadata" => %{
          "promptTokenCount" => 10,
          "candidatesTokenCount" => 20,
          "totalTokenCount" => 30
        },
        "candidates" => [
          %{
            "groundingMetadata" => %{
              "webSearchQueries" => ["q1", "q2"]
            }
          }
        ]
      }

      {:ok, usage} = Google.extract_usage(body, model)
      assert usage[:tool_usage][:web_search][:count] == 1
      assert usage[:tool_usage][:web_search][:unit] == :call
    end

    test "extract_usage returns usage map from ReqLLM.Response structs" do
      {:ok, model} = ReqLLM.model("google:gemini-4-hydrogen")
      expected_usage = %{input_tokens: 12, output_tokens: 8, total_tokens: 20}

      resp_with_usage = %ReqLLM.Response{
        id: "resp_1",
        model: "gemini-4-hydrogen",
        context: %ReqLLM.Context{},
        usage: expected_usage
      }

      assert {:ok, ^expected_usage} = Google.extract_usage(resp_with_usage, model)

      resp_without_usage = %ReqLLM.Response{
        id: "resp_2",
        model: "gemini-4-hydrogen",
        context: %ReqLLM.Context{},
        usage: nil
      }

      assert {:error, :no_usage_found} = Google.extract_usage(resp_without_usage, model)
    end
  end
end

defmodule ReqLLM.Step.UsageTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers

  alias ReqLLM.Step.Usage

  # Shared helpers
  defp mock_request(options \\ [], private \\ %{}) do
    %Req.Request{options: options, private: private}
  end

  defp mock_response(body, private \\ %{}) do
    %Req.Response{body: body, private: private}
  end

  defp assert_request_preserved(original_req, updated_req, additional_checks) do
    for {field, value} <- Map.from_struct(original_req) do
      case field do
        :response_steps ->
          for check <- additional_checks, do: check.(updated_req)

        :private ->
          # Allow private to be updated when model is provided
          :ok

        _ ->
          assert Map.get(updated_req, field) == value
      end
    end
  end

  defp setup_telemetry do
    test_pid = self()
    ref = System.unique_integer([:positive])
    handler_id = "test-usage-handler-#{ref}"

    :telemetry.attach(
      handler_id,
      [:req_llm, :token_usage],
      fn name, measurements, metadata, _ ->
        send(test_pid, {:telemetry_event, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    {:ok, test_pid: test_pid}
  end

  describe "attach/2" do
    test "attaches usage step and preserves request structure" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})

      request = %Req.Request{
        options: [test: "value"],
        headers: [{"content-type", "application/json"}]
      }

      updated_request = Usage.attach(request, model)

      assert_request_preserved(request, updated_request, [
        fn req -> assert Keyword.has_key?(req.response_steps, :llm_usage) end,
        fn req -> assert req.response_steps[:llm_usage] == (&Usage.handle/1) end
      ])

      assert updated_request.private[:req_llm_model] == model
    end

    test "handles nil model gracefully" do
      request = mock_request()
      updated_request = Usage.attach(request, nil)

      assert Keyword.has_key?(updated_request.response_steps, :llm_usage)
      assert updated_request.private[:req_llm_model] == nil
    end

    test "can insert usage before an existing response step" do
      request = %Req.Request{
        response_steps: [decode: &Function.identity/1, telemetry: &Function.identity/1]
      }

      updated_request = Usage.attach(request, nil, before: :telemetry)

      assert Keyword.keys(updated_request.response_steps) == [:decode, :llm_usage, :telemetry]
      assert updated_request.response_steps[:llm_usage] == (&Usage.handle/1)
    end
  end

  describe "handle/1 - usage extraction and processing" do
    setup do
      setup_telemetry()
    end

    @usage_formats [
      # {format_name, response_body, expected_input, expected_output, expected_reasoning}
      {"OpenAI format", %{"usage" => %{"prompt_tokens" => 100, "completion_tokens" => 50}}, 100,
       50, 0},
      {"OpenAI with reasoning",
       %{
         "usage" => %{
           "prompt_tokens" => 100,
           "completion_tokens" => 50,
           "completion_tokens_details" => %{"reasoning_tokens" => 25}
         }
       }, 100, 50, 25},
      {"Anthropic format", %{"usage" => %{"input_tokens" => 200, "output_tokens" => 75}}, 200, 75,
       0},
      {"Direct tokens", %{"prompt_tokens" => 150, "completion_tokens" => 80}, 150, 80, 0},
      {"Alt direct tokens", %{"input_tokens" => 120, "output_tokens" => 60}, 120, 60, 0}
    ]

    for {format_name, response_body, expected_input, expected_output, expected_reasoning} <-
          @usage_formats do
      test "extracts usage from #{format_name}" do
        model = %LLMDB.Model{provider: :test, id: "test-model"}
        request = mock_request(model: model)
        response = mock_response(unquote(Macro.escape(response_body)))

        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.tokens.input == unquote(expected_input)
        assert usage_data.tokens.output == unquote(expected_output)
        assert usage_data.tokens.reasoning == unquote(expected_reasoning)
      end
    end

    test "preserves total_tokens when provided in usage" do
      model = %LLMDB.Model{provider: :test, id: "test-model"}
      request = mock_request(model: model)

      response =
        mock_response(%{
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 20, "total_tokens" => 50}
        })

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.total_tokens == 50
    end

    test "preserves totalTokenCount when provided in usage" do
      model = %LLMDB.Model{provider: :test, id: "test-model"}
      request = mock_request(model: model)

      response =
        mock_response(%{
          "usage" => %{"input_tokens" => 5, "output_tokens" => 7, "totalTokenCount" => 20}
        })

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.total_tokens == 20
    end

    test "emits telemetry and calculates cost" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)
      response = mock_response(%{"usage" => %{"prompt_tokens" => 100, "completion_tokens" => 50}})

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.cost == 0.000003

      {measurements, metadata} = assert_receive_usage_telemetry(model)
      assert measurements.cost == 0.000003
      assert metadata.model == model
    end

    test "preserves existing private data" do
      model = %LLMDB.Model{provider: :test, id: "test-model"}
      request = mock_request(model: model)
      existing_private = %{req_llm: %{other_data: "preserved"}, other_key: "also_preserved"}

      response =
        mock_response(
          %{"usage" => %{"prompt_tokens" => 100, "completion_tokens" => 50}},
          existing_private
        )

      {_req, updated_resp} = Usage.handle({request, response})

      assert updated_resp.private[:req_llm][:other_data] == "preserved"
      assert updated_resp.private[:other_key] == "also_preserved"
      assert updated_resp.private[:req_llm][:usage] != nil
    end

    test "uses provider module from private model when options model is string" do
      model = %LLMDB.Model{
        provider: :google,
        id: "gemini-2.5-flash",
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

      request = mock_request([model: model.id], %{req_llm_model: model})

      response =
        mock_response(%{
          "usageMetadata" => %{
            "promptTokenCount" => 10,
            "candidatesTokenCount" => 5,
            "totalTokenCount" => 15
          },
          "candidates" => [
            %{
              "groundingMetadata" => %{
                "webSearchQueries" => ["query"]
              }
            }
          ]
        })

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.tool_usage.web_search.count == 1
    end
  end

  describe "handle/1 - cost calculation" do
    @cost_scenarios [
      # {description, cost_map, input_tokens, output_tokens, expected_cost}
      {"atom keys", %{input: 0.003, output: 0.015}, 1000, 500, 0.000011},
      {"string keys", %{"input" => 0.002, "output" => 0.004}, 1000, 1000, 0.000006},
      {"no cost", nil, 1000, 500, nil},
      {"incomplete cost", %{input: 0.002}, 100, 50, nil}
    ]

    for {description, cost_map, input_tokens, output_tokens, expected_cost} <- @cost_scenarios do
      test "handles cost calculation: #{description}" do
        model = %LLMDB.Model{
          provider: :test,
          id: "test-model",
          pricing: pricing_from_cost(unquote(Macro.escape(cost_map)))
        }

        request = mock_request(model: model)

        response =
          mock_response(%{
            "usage" => %{
              "prompt_tokens" => unquote(input_tokens),
              "completion_tokens" => unquote(output_tokens)
            }
          })

        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.cost == unquote(expected_cost)
      end
    end

    test "keeps the cost summary on a raw response and clears a stale one" do
      model = %LLMDB.Model{
        provider: :test,
        id: "test-model",
        pricing: pricing_from_cost(%{input: 2.0, output: 8.0})
      }

      response =
        mock_response(%{"usage" => %{"prompt_tokens" => 1_000, "completion_tokens" => 100}})

      {_req, priced} = Usage.handle({mock_request(model: model), response})

      assert %{model: %{provider: :test, id: "test-model"}, line_items: [_ | _] = items} =
               priced.private[:req_llm][:cost]

      assert Enum.find(items, &(&1.id == "token.input")).rate_inputs ==
               %{rate: 2.0, per: 1_000_000, multipliers: []}

      unpriced = %{model | pricing: pricing_from_cost(nil)}
      {_req, cleared} = Usage.handle({mock_request(model: unpriced), priced})

      refute Map.has_key?(cleared.private[:req_llm], :cost)

      failed = %{priced | body: %{"error" => %{"message" => "rate limited"}}}
      {_req, without_usage} = Usage.handle({mock_request(model: model), failed})

      refute Map.has_key?(without_usage.private[:req_llm], :cost)
    end

    test "rounds cost to 6 decimal places" do
      model = %LLMDB.Model{
        provider: :test,
        id: "test-model",
        pricing: pricing_from_cost(%{input: 0.0033333, output: 0.0066666})
      }

      request = mock_request(model: model)

      response =
        mock_response(%{"usage" => %{"prompt_tokens" => 333, "completion_tokens" => 666}})

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert is_float(usage_data.cost)
      cost_str = Float.to_string(usage_data.cost)
      decimal_places = String.split(cost_str, ".") |> List.last() |> String.length()
      assert decimal_places <= 6
    end

    test "calculates tool usage cost with pricing components" do
      model = %LLMDB.Model{
        provider: :test,
        id: "test-model",
        pricing: %{
          components: [
            %{id: "token.input", kind: "token", per: 1_000_000, rate: 1.0},
            %{id: "token.output", kind: "token", per: 1_000_000, rate: 2.0},
            %{
              id: "tool.web_search",
              kind: "tool",
              tool: "web_search",
              unit: "query",
              per: 1,
              rate: 0.5
            }
          ]
        }
      }

      request = mock_request(model: model)

      response =
        mock_response(%{
          "usage" => %{
            "prompt_tokens" => 1_000_000,
            "completion_tokens" => 0,
            "tool_usage" => %{"web_search" => %{"count" => 2, "unit" => "query"}}
          }
        })

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.cost == 2.0
      assert usage_data.input_cost == 1.0
      assert usage_data.output_cost == 0.0
    end
  end

  describe "handle/1 - model resolution" do
    test "prefers model from private over options" do
      private_model =
        %LLMDB.Model{
          provider: :anthropic,
          id: "claude-3-5-sonnet",
          pricing: pricing_from_cost(%{input: 0.003, output: 0.015})
        }

      options_model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = %Req.Request{
        private: %{req_llm_model: private_model},
        options: [model: options_model]
      }

      response = mock_response(%{"usage" => %{"input_tokens" => 1000, "output_tokens" => 1000}})

      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      # Should use private_model's pricing
      assert usage_data.cost == 0.000018
    end

    @model_sources [
      {"from private", %{req_llm_model: %LLMDB.Model{provider: :test, id: "test"}}, []},
      {"from options", %{}, [model: %LLMDB.Model{provider: :test, id: "test"}]}
    ]

    for {source_name, private, options} <- @model_sources do
      test "finds model #{source_name}" do
        request = %Req.Request{
          private: unquote(Macro.escape(private)),
          options: unquote(Macro.escape(options))
        }

        response =
          mock_response(%{"usage" => %{"prompt_tokens" => 100, "completion_tokens" => 50}})

        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.tokens.input == 100
      end
    end
  end

  describe "handle/1 - error cases" do
    @error_scenarios [
      {"no usage data", %{"other_data" => "no usage here"}},
      {"nil response body", nil},
      {"non-map response body", "string body"},
      {"malformed usage data",
       %{"usage" => %{"prompt_tokens" => "not_a_number", "completion_tokens" => 50}}}
    ]

    for {description, response_body} <- @error_scenarios do
      test "handles #{description}" do
        model = %LLMDB.Model{provider: :test, id: "test-model"}
        request = mock_request(model: model)
        response = mock_response(unquote(Macro.escape(response_body)))

        {returned_req, returned_resp} = Usage.handle({request, response})

        if unquote(description) == "malformed usage data" do
          # Special case - malformed data still gets extracted
          usage_data = returned_resp.private[:req_llm][:usage]
          assert usage_data.tokens.input == "not_a_number"
          assert usage_data.cost == nil
        else
          # Should return unchanged
          assert returned_req == request
          assert returned_resp == response
        end
      end
    end

    test "returns unchanged when model cannot be found" do
      request = mock_request()
      response = mock_response(%{"usage" => %{"prompt_tokens" => 100, "completion_tokens" => 50}})

      {returned_req, returned_resp} = Usage.handle({request, response})

      assert returned_req == request
      assert returned_resp == response
    end

    test "handles invalid model in options" do
      request = mock_request(id: "not_a_model_struct")
      response = mock_response(%{"usage" => %{"prompt_tokens" => 100, "completion_tokens" => 50}})

      {returned_req, returned_resp} = Usage.handle({request, response})

      assert returned_req == request
      assert returned_resp == response
    end
  end

  describe "handle/1 - reasoning token edge cases" do
    @reasoning_scenarios [
      {"valid reasoning tokens", 35, 35},
      {"zero reasoning tokens", 0, 0},
      {"missing reasoning tokens", nil, 0},
      {"non-integer reasoning tokens", "not_a_number", 0}
    ]

    for {description, reasoning_value, expected_reasoning} <- @reasoning_scenarios do
      test "handles #{description}" do
        {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})
        request = mock_request(model: model)

        response_body = %{
          "usage" => %{
            "prompt_tokens" => 100,
            "completion_tokens" => 50
          }
        }

        response_body =
          case unquote(reasoning_value) do
            nil ->
              response_body

            val ->
              response_body
              |> put_in(["usage", "completion_tokens_details"], %{})
              |> put_in(["usage", "completion_tokens_details", "reasoning_tokens"], val)
          end

        response = mock_response(response_body)

        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.tokens.reasoning == unquote(expected_reasoning)
      end
    end
  end

  describe "handle/1 - cached tokens support" do
    setup do
      setup_telemetry()
    end

    test "extracts cached tokens from OpenAI usage format" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      # OpenAI format with cached tokens in prompt_tokens_details
      response_body = %{
        "usage" => %{
          "prompt_tokens" => 2006,
          "completion_tokens" => 300,
          "total_tokens" => 2306,
          "prompt_tokens_details" => %{
            "cached_tokens" => 1920
          },
          "completion_tokens_details" => %{
            "reasoning_tokens" => 0
          }
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 2006
      assert usage_data.tokens.output == 300
      assert usage_data.tokens.reasoning == 0
      assert usage_data.tokens.cached_input == 1920

      # Check cost calculation with cached vs uncached split
      # Uncached: 86 tokens * 0.01 / 1000000 = 0.00000086
      # Cached: 1920 tokens * 0.005 / 1000000 = 0.0000096
      # Input cost: 0.00000086 + 0.0000096 = 0.000010460
      # Output cost: 300 * 0.03 / 1000000 = 0.000009
      # Total: 0.000019460
      expected_cost = billing_cost(model, response_body["usage"])

      assert usage_data.cost == expected_cost.total
      assert usage_data.input_cost == expected_cost.input_cost
      assert usage_data.output_cost == expected_cost.output_cost
    end

    test "reports unknown pricing when cached tokens have no cache rate" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 1000,
          "completion_tokens" => 100,
          "prompt_tokens_details" => %{"cached_tokens" => 500}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.cached_input == 500

      assert usage_data.cost == nil
      assert usage_data.pricing.status == :unknown
    end

    test "keeps the cache count presence facts on the response and the step usage" do
      model = %LLMDB.Model{provider: :openai, id: "gpt-4"}
      reported = %{input: true, output: true, cache_read: true, cache_write: false}

      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: nil,
        usage: %{
          input_tokens: 1000,
          output_tokens: 200,
          total_tokens: 1200,
          cached_tokens: 0,
          usage_reported: Map.take(reported, [:cache_read, :cache_write])
        },
        finish_reason: nil
      }

      {_req, updated_resp} =
        Usage.handle({mock_request(model: model), mock_response(response_body)})

      assert updated_resp.body.usage.usage_reported == reported
      assert updated_resp.private.req_llm.usage.tokens.usage_reported == reported
    end

    test "handles Response struct with cached tokens" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: nil,
        usage: %{
          input_tokens: 1000,
          output_tokens: 200,
          total_tokens: 1200,
          # Simulate cached tokens already extracted by provider
          cached_tokens: 800
        },
        finish_reason: nil
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      # Check Response.usage includes cached_tokens and correct costs
      response_usage = updated_resp.body.usage
      assert response_usage.input_tokens == 1000
      assert response_usage.output_tokens == 200
      assert response_usage.cached_tokens == 800

      # Cost calculation: uncached=200, cached=800
      # Input: (200*0.01 + 800*0.005)/1000000 = 0.000006
      # Output: 200*0.03/1000000 = 0.000006
      # Total: 0.000012
      expected_input_cost = Float.round((200 * 0.01 + 800 * 0.005) / 1_000_000, 6)
      expected_output_cost = Float.round(200 * 0.03 / 1_000_000, 6)

      assert response_usage.input_cost == expected_input_cost
      assert response_usage.output_cost == expected_output_cost
      assert response_usage.total_cost == expected_input_cost + expected_output_cost
    end

    test "uses cache_read pricing when cached_input not specified" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cache_read: 0.005})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 1000,
          "completion_tokens" => 100,
          "prompt_tokens_details" => %{"cached_tokens" => 600}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 1000
      assert usage_data.tokens.output == 100
      assert usage_data.tokens.cached_input == 600

      # Cost calculation with cache_read fallback:
      # Uncached: 400 tokens * 0.01 / 1000000 = 0.000004
      # Cached: 600 tokens * 0.005 / 1000000 = 0.000003
      # Input cost: 0.000004 + 0.000003 = 0.000007
      # Output cost: 100 * 0.03 / 1000000 = 0.000003
      # Total: 0.00001
      expected_input_cost = Float.round((400 * 0.01 + 600 * 0.005) / 1_000_000, 6)
      expected_output_cost = Float.round(100 * 0.03 / 1_000_000, 6)
      expected_total_cost = Float.round(expected_input_cost + expected_output_cost, 6)

      assert usage_data.cost == expected_total_cost
      assert usage_data.input_cost == expected_input_cost
      assert usage_data.output_cost == expected_output_cost
    end

    test "extracts Anthropic cache_read_input_tokens format" do
      # Tests fix for bug where Anthropic's cache_read_input_tokens was not recognized
      model = %LLMDB.Model{
        provider: :anthropic,
        id: "claude-3-5-sonnet",
        pricing:
          pricing_from_cost(%{input: 3.0, output: 15.0, cache_read: 0.3, cache_write: 3.75})
      }

      request = mock_request(model: model)

      # Anthropic format: input_tokens is NEW tokens only (excludes cached)
      # Detected by presence of cache_read_input_tokens field
      response_body = %{
        "usage" => %{
          "input_tokens" => 1000,
          "output_tokens" => 200,
          "cache_read_input_tokens" => 800,
          "cache_creation_input_tokens" => 100
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 1000
      assert usage_data.tokens.output == 200
      assert usage_data.tokens.cached_input == 800
      assert usage_data.tokens.cache_creation == 100

      # Anthropic semantics: input_tokens (1000) is NEW tokens, not total
      # Cost breakdown:
      # Regular tokens: 1000 at $3.0/M (this IS input_tokens for Anthropic)
      # Cache read tokens: 800 at $0.3/M
      # Cache write tokens: 100 at $3.75/M

      expected_cost = billing_cost(model, response_body["usage"])

      assert usage_data.input_cost == expected_cost.input_cost
      assert usage_data.output_cost == expected_cost.output_cost
      assert usage_data.cost == expected_cost.total
    end

    test "extracts AWS Bedrock cacheReadInputTokens format" do
      # Tests that Bedrock's camelCase cache token fields are recognized
      # Use a generic provider to test fallback extraction (Bedrock provider has special handling)
      model = %LLMDB.Model{
        provider: :test,
        id: "test-model",
        pricing:
          pricing_from_cost(%{input: 3.0, output: 15.0, cache_read: 0.3, cache_write: 3.75})
      }

      request = mock_request(model: model)

      # AWS Bedrock format (camelCase) uses Anthropic semantics:
      # input_tokens is NEW tokens only (excludes cached)
      response_body = %{
        "usage" => %{
          "input_tokens" => 1000,
          "output_tokens" => 200,
          "cacheReadInputTokens" => 600,
          "cacheWriteInputTokens" => 150
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 1000
      assert usage_data.tokens.output == 200
      assert usage_data.tokens.cached_input == 600
      assert usage_data.tokens.cache_creation == 150

      # Bedrock uses Anthropic semantics: input_tokens (1000) is NEW tokens
      # Cost breakdown:
      # Regular tokens: 1000 at $3.0/M (this IS input_tokens for Bedrock)
      # Cache read tokens: 600 at $0.3/M
      # Cache write tokens: 150 at $3.75/M
      expected_cost = billing_cost(model, response_body["usage"])

      assert usage_data.input_cost == expected_cost.input_cost
      assert usage_data.output_cost == expected_cost.output_cost
      assert usage_data.cost == expected_cost.total
    end

    test "handles edge cases with cached tokens" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      test_cases = [
        # Cached tokens > input tokens (should be clamped)
        %{
          "usage" => %{
            "prompt_tokens" => 100,
            "completion_tokens" => 50,
            "prompt_tokens_details" => %{"cached_tokens" => 150}
          }
        },
        # Cached tokens = 0
        %{
          "usage" => %{
            "prompt_tokens" => 100,
            "completion_tokens" => 50,
            "prompt_tokens_details" => %{"cached_tokens" => 0}
          }
        },
        # Non-integer cached tokens (should be converted)
        %{
          "usage" => %{
            "prompt_tokens" => 100,
            "completion_tokens" => 50,
            "prompt_tokens_details" => %{"cached_tokens" => 80.7}
          }
        }
      ]

      for {response_body, expected_cached} <- Enum.zip(test_cases, [100, 0, 80]) do
        response = mock_response(response_body)
        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.tokens.cached_input == expected_cached
      end
    end
  end

  describe "token clamping behavior" do
    setup do
      setup_telemetry()
    end

    test "clamps cached tokens when greater than input tokens" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 500,
          "completion_tokens" => 200,
          "prompt_tokens_details" => %{"cached_tokens" => 750}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 500
      assert usage_data.tokens.cached_input == 500

      assert usage_data.pricing.status == :unknown
      refute Map.has_key?(usage_data, :total_cost)
    end

    test "clamps cached tokens when less than 0" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 300,
          "completion_tokens" => 150,
          "prompt_tokens_details" => %{"cached_tokens" => -50}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 300
      assert usage_data.tokens.cached_input == 0

      assert usage_data.pricing.status == :unknown
      refute Map.has_key?(usage_data, :total_cost)
    end

    test "handles input tokens = 0 with cached tokens set to 0" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 0,
          "completion_tokens" => 100,
          "prompt_tokens_details" => %{"cached_tokens" => 25}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 0
      assert usage_data.tokens.cached_input == 0

      assert usage_data.pricing.status == :unknown
      refute Map.has_key?(usage_data, :total_cost)
    end

    test "handles invalid cached token values by defaulting to 0" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      invalid_values = ["string", nil, %{invalid: "map"}, [1, 2, 3]]

      for invalid_value <- invalid_values do
        response_body = %{
          "usage" => %{
            "prompt_tokens" => 200,
            "completion_tokens" => 80,
            "prompt_tokens_details" => %{"cached_tokens" => invalid_value}
          }
        }

        response = mock_response(response_body)
        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.tokens.input == 200
        assert usage_data.tokens.cached_input == 0

        if is_nil(invalid_value) do
          assert is_number(usage_data.total_cost)
        else
          assert usage_data.pricing.status == :unknown
          refute Map.has_key?(usage_data, :total_cost)
        end
      end
    end

    test "truncates float cached token values to integers" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      float_test_cases = [
        {123.45, 123},
        {67.89, 67},
        {0.9, 0},
        {999.1, 999}
      ]

      for {float_value, expected_int} <- float_test_cases do
        response_body = %{
          "usage" => %{
            "prompt_tokens" => 1000,
            "completion_tokens" => 100,
            "prompt_tokens_details" => %{"cached_tokens" => float_value}
          }
        }

        response = mock_response(response_body)
        {_req, updated_resp} = Usage.handle({request, response})

        usage_data = updated_resp.private[:req_llm][:usage]
        assert usage_data.tokens.input == 1000
        assert usage_data.tokens.cached_input == expected_int

        assert usage_data.pricing.status == :unknown
        refute Map.has_key?(usage_data, :total_cost)
      end
    end

    test "normal valid case with cached tokens between 0 and input tokens" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 800,
          "completion_tokens" => 300,
          "prompt_tokens_details" => %{"cached_tokens" => 400}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 800
      assert usage_data.tokens.cached_input == 400

      # Cost calculation: 400 uncached at 0.01, 400 cached at 0.005
      # 0.000004
      uncached_cost = 400 * 0.01 / 1_000_000
      # 0.000002
      cached_cost = 400 * 0.005 / 1_000_000
      expected_input_cost = Float.round(uncached_cost + cached_cost, 6)
      expected_output_cost = Float.round(300 * 0.03 / 1_000_000, 6)
      expected_total_cost = Float.round(expected_input_cost + expected_output_cost, 6)

      assert usage_data.input_cost == expected_input_cost
      assert usage_data.output_cost == expected_output_cost
      assert usage_data.cost == expected_total_cost

      # Verify telemetry includes clamped values
      {measurements, _metadata} = assert_receive_usage_telemetry(model)
      assert measurements.cost == expected_total_cost
      assert measurements.input_cost == expected_input_cost
      assert measurements.output_cost == expected_output_cost
    end

    test "clamping works with Response struct usage" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03, cached_input: 0.005})
      }

      request = mock_request(model: model)

      # Test Response struct with cached_tokens > input_tokens
      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: nil,
        usage: %{
          input_tokens: 250,
          output_tokens: 100,
          total_tokens: 350,
          cached_tokens: 400
        },
        finish_reason: nil
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      # Check Response.usage has clamped cached_tokens
      response_usage = updated_resp.body.usage
      assert response_usage.input_tokens == 250
      assert response_usage.output_tokens == 100
      # Should be clamped to input_tokens
      assert response_usage.cached_tokens == 250

      assert response_usage.pricing.status == :unknown
      refute Map.has_key?(response_usage, :total_cost)
    end
  end

  describe "handle/1 - Response struct with cost breakdown" do
    setup do
      setup_telemetry()
    end

    test "extracts usage from Response struct and adds cost fields" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)

      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: nil,
        usage: %{input_tokens: 100, output_tokens: 50, total_tokens: 150},
        finish_reason: nil
      }

      response = mock_response(response_body)

      {_req, updated_resp} = Usage.handle({request, response})

      # Check private storage has breakdown
      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 100
      assert usage_data.tokens.output == 50
      assert usage_data.cost == 0.000003
      assert usage_data.input_cost == 0.000001
      assert usage_data.output_cost == 0.000002
      assert usage_data.total_cost == 0.000003

      # Check Response.usage now includes cost fields
      response_usage = updated_resp.body.usage
      assert response_usage.input_tokens == 100
      assert response_usage.output_tokens == 50
      assert response_usage.total_tokens == 150
      assert response_usage.input_cost == 0.000001
      assert response_usage.output_cost == 0.000002
      assert response_usage.total_cost == 0.000003

      # Check telemetry includes breakdown
      {measurements, metadata} = assert_receive_usage_telemetry(model)
      assert measurements.cost == 0.000003
      assert measurements.input_cost == 0.000001
      assert measurements.output_cost == 0.000002
      assert measurements.total_cost == 0.000003
      assert metadata.model == model
    end

    test "adds cost data when missing from Response struct" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)

      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: nil,
        usage: %{input_tokens: 100, output_tokens: 50, total_tokens: 150},
        finish_reason: nil
      }

      response = mock_response(response_body)

      {_req, updated_resp} = Usage.handle({request, response})

      # Check cost fields are added
      response_usage = updated_resp.body.usage
      assert response_usage.input_tokens == 100
      assert response_usage.output_tokens == 50
      assert response_usage.total_tokens == 150
      assert is_number(response_usage.input_cost)
      assert is_number(response_usage.output_cost)
      assert is_number(response_usage.total_cost)
    end

    test "preserves compute units and does not price incomplete usage" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-6-luna",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)

      response_body = %ReqLLM.Response{
        id: "decision-id",
        model: "gpt-6-luna",
        context: ReqLLM.Context.new(),
        object: %{"urgent" => %{"type" => "boolean", "probability" => 0.9}},
        usage: ReqLLM.Usage.normalize(%{input_tokens: 100, output_tokens: 5, compute_units: 2})
      }

      {_request, updated_response} = Usage.handle({request, mock_response(response_body)})
      response_usage = updated_response.body.usage

      assert response_usage.compute_units == 2
      refute response_usage.billing_usage_complete
      assert response_usage.pricing.status == :unknown
      refute Map.has_key?(response_usage, :total_cost)
    end

    test "handles Response struct with malformed usage gracefully" do
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})
      request = mock_request(model: model)

      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: nil,
        usage: %{input_tokens: "not_a_number", output_tokens: 50, total_tokens: 150},
        finish_reason: nil
      }

      response = mock_response(response_body)

      {_req, updated_resp} = Usage.handle({request, response})

      # Should not add cost fields when tokens are malformed
      response_usage = updated_resp.body.usage
      assert response_usage.input_tokens == "not_a_number"
      assert response_usage.output_tokens == 50
      refute Map.has_key?(response_usage, :input_cost)
      refute Map.has_key?(response_usage, :output_cost)
      refute Map.has_key?(response_usage, :total_cost)
    end

    test "preserves Response fields when adding cost breakdown" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)

      original_message = %ReqLLM.Message{
        role: :assistant,
        content: [%{type: :text, text: "Hello"}]
      }

      response_body = %ReqLLM.Response{
        id: "test-id",
        model: model,
        context: %ReqLLM.Context{messages: []},
        message: original_message,
        usage: %{input_tokens: 100, output_tokens: 50},
        finish_reason: :stop,
        provider_meta: %{custom: "data"}
      }

      response = mock_response(response_body)

      {_req, updated_resp} = Usage.handle({request, response})

      # All original fields should be preserved
      assert updated_resp.body.id == "test-id"
      assert updated_resp.body.model == model
      assert updated_resp.body.message == original_message
      assert updated_resp.body.finish_reason == :stop
      assert updated_resp.body.provider_meta == %{custom: "data"}

      # And cost fields should be added
      assert updated_resp.body.usage.input_cost == 0.000001
      assert updated_resp.body.usage.output_cost == 0.000002
      assert updated_resp.body.usage.total_cost == 0.000003
    end
  end

  describe "integration with Req pipeline" do
    test "usage step works properly in Req pipeline" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4",
        pricing: pricing_from_cost(%{input: 0.01, output: 0.03})
      }

      request = mock_request(model: model)
      updated_request = Usage.attach(request, model)

      mock_response =
        mock_response(%{"usage" => %{"prompt_tokens" => 150, "completion_tokens" => 75}})

      response_step_fun = updated_request.response_steps[:llm_usage]
      {_req, processed_response} = response_step_fun.({updated_request, mock_response})

      usage_data = processed_response.private[:req_llm][:usage]
      assert usage_data.tokens.input == 150
      assert usage_data.tokens.output == 75
      assert usage_data.cost == 0.000003
    end
  end

  describe "handle/1 - Google Gemini thinking token costing" do
    setup do
      setup_telemetry()
    end

    test "preserves add_reasoning_to_cost flag from provider-extracted usage" do
      model = %LLMDB.Model{
        provider: :google,
        id: "gemini-2.5-flash",
        pricing: pricing_from_cost(%{input: 0.30, output: 2.50})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "input_tokens" => 1000,
          "output_tokens" => 500,
          "reasoning_tokens" => 200,
          "add_reasoning_to_cost" => true
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 1000
      assert usage_data.tokens.output == 500
      assert usage_data.tokens.reasoning == 200

      expected_input_cost = Float.round(1000 * 0.30 / 1_000_000, 6)
      expected_output_cost = Float.round((500 + 200) * 2.50 / 1_000_000, 6)
      expected_total_cost = Float.round(expected_input_cost + expected_output_cost, 6)

      assert usage_data.input_cost == expected_input_cost
      assert usage_data.output_cost == expected_output_cost
      assert usage_data.cost == expected_total_cost
    end

    test "sets add_reasoning_to_cost flag when thoughtsTokenCount key is present" do
      model = %LLMDB.Model{
        provider: :google,
        id: "gemini-2.5-flash",
        pricing: pricing_from_cost(%{input: 0.30, output: 2.50})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "input_tokens" => 1000,
          "output_tokens" => 500,
          "reasoning_tokens" => 200,
          "thoughtsTokenCount" => 200
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 1000
      assert usage_data.tokens.output == 500
      assert usage_data.tokens.reasoning == 200

      expected_input_cost = Float.round(1000 * 0.30 / 1_000_000, 6)
      expected_output_cost = Float.round((500 + 200) * 2.50 / 1_000_000, 6)

      assert usage_data.input_cost == expected_input_cost
      assert usage_data.output_cost == expected_output_cost
    end

    test "does not add reasoning to cost for non-Gemini providers by default" do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4o",
        pricing: pricing_from_cost(%{input: 2.50, output: 10.0})
      }

      request = mock_request(model: model)

      response_body = %{
        "usage" => %{
          "prompt_tokens" => 1000,
          "completion_tokens" => 700,
          "completion_tokens_details" => %{"reasoning_tokens" => 200}
        }
      }

      response = mock_response(response_body)
      {_req, updated_resp} = Usage.handle({request, response})

      usage_data = updated_resp.private[:req_llm][:usage]
      assert usage_data.tokens.input == 1000
      assert usage_data.tokens.output == 700
      assert usage_data.tokens.reasoning == 200

      expected_input_cost = Float.round(1000 * 2.50 / 1_000_000, 6)
      expected_output_cost = Float.round(700 * 10.0 / 1_000_000, 6)

      assert usage_data.input_cost == expected_input_cost
      assert usage_data.output_cost == expected_output_cost
    end
  end

  defp assert_receive_usage_telemetry(model, timeout \\ 1_000) do
    receive_usage_telemetry(model, System.monotonic_time(:millisecond) + timeout)
  end

  defp receive_usage_telemetry(model, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:telemetry_event, [:req_llm, :token_usage], measurements, metadata} ->
        if metadata.model == model do
          {measurements, metadata}
        else
          receive_usage_telemetry(model, deadline)
        end
    after
      timeout ->
        flunk("Expected usage telemetry for model #{inspect(model)}")
    end
  end
end

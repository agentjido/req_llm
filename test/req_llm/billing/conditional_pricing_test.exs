defmodule ReqLLM.ConditionalPricingTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.Billing
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Runtime
  alias ReqLLM.StreamServer
  alias ReqLLM.Usage.Cost

  setup do
    Process.flag(:trap_exit, true)
    :ok
  end

  setup_all do
    components =
      for {period, suffix, input, output, cache} <- [
            {"off_peak", "", 0.15, 0.6, 0.003},
            {"peak", ".peak", 0.3, 1.2, 0.006}
          ],
          {id, rate} <- [
            {"token.input", input},
            {"token.output", output},
            {"token.cache_read", cache}
          ] do
        %{
          id: id <> suffix,
          kind: "token",
          per: 1_000_000,
          rate: rate,
          applies_when: %{pricing_period: period},
          charge_scope: "full_request"
        }
      end

    %{
      deepseek: %LLMDB.Model{
        provider: :deepseek,
        id: "deepseek-v4-flash",
        capabilities: %{chat: true, reasoning: %{enabled: true}},
        pricing: %{
          currency: "USD",
          components: components,
          excluded_cost_components: ["token.reasoning"]
        }
      }
    }
  end

  test "OpenAI selects a whole-request tier using cached prompt tokens" do
    model = ReqLLM.model!("openai:gpt-6-sol")
    context = %{api: "responses", service_tier: "default", regional_processing: false}

    at_boundary = %{
      input_tokens: 272_000,
      output_tokens: 100_000,
      cached_tokens: 20_000,
      cache_creation_tokens: 10_000
    }

    assert {:ok, short} = Billing.calculate(at_boundary, model, context)
    assert short.total == 1.513

    assert {:ok, long} =
             Billing.calculate(%{at_boundary | input_tokens: 272_001}, model, context)

    assert long.total == 2.526004
    assert Enum.find(long.line_items, &(&1.id == "token.input.long_context")).count == 242_001
    assert Enum.find(long.line_items, &(&1.id == "token.cache_read.long_context")).count == 20_000

    assert Enum.find(long.line_items, &(&1.id == "token.cache_write.long_context")).count ==
             10_000

    separate_input = %{
      input_tokens: 250_001,
      output_tokens: 100_000,
      cache_read_tokens: 22_000,
      input_includes_cached: false
    }

    assert {:ok, separate} = Billing.calculate(separate_input, model, context)
    assert Enum.any?(separate.line_items, &(&1.id == "token.input.long_context"))
    assert Enum.find(separate.line_items, &(&1.id == "token.input.long_context")).count == 250_001
  end

  test "image generation prices a per-image tariff without token usage" do
    model = %LLMDB.Model{
      provider: :openai,
      id: "gpt-image-1.5",
      pricing: %{
        currency: "USD",
        components: [
          %{
            id: "image.1024x1024.medium",
            kind: "image",
            per: 1,
            rate: 0.04,
            size_class: "1024x1024:medium"
          }
        ]
      }
    }

    ReqLLM.HTTP.Test.stub(__MODULE__, fn _req ->
      ReqLLM.HTTP.Test.json(%{
        "created" => 1234,
        "data" => [%{"b64_json" => Base.encode64("image")}]
      })
    end)

    assert {:ok, response} =
             ReqLLM.generate_image(model, "A blue square",
               api_key: "test-key",
               http_options: [adapter: {ReqLLM.HTTP.Test, __MODULE__}]
             )

    assert response.usage.total_cost == 0.04
    assert response.usage.pricing == %{status: :priced, currency: "USD", total: 0.04}
  end

  test "non-token charges do not infer a zero-token pricing band from missing usage" do
    component = %{
      id: "storage.cache",
      kind: "storage",
      meter: "cache_storage_token_hours",
      per: 1_000_000,
      rate: 2.0
    }

    model = %LLMDB.Model{
      provider: :test,
      id: "storage-only",
      pricing: %{currency: "USD", components: [component]}
    }

    usage = %{cache_storage_token_hours: 1_000_000}
    assert {:ok, charge} = Billing.calculate(usage, model)
    assert charge.total == 2.0
    assert {:ok, ^charge} = Billing.calculate(ReqLLM.Usage.normalize(usage), model)

    conditional = Map.put(component, :applies_when, %{input_tokens: %{lte: 100}})
    model = %{model | pricing: %{currency: "USD", components: [conditional]}}
    assert {:ok, nil} = Billing.calculate(usage, model)
    assert {:ok, nil} = Billing.calculate(ReqLLM.Usage.normalize(usage), model)
  end

  test "tool-only charges do not require token counters" do
    model = %LLMDB.Model{
      provider: :test,
      id: "tool-only",
      pricing: %{
        currency: "USD",
        components: [
          %{id: "tool.web_search", kind: "tool", tool: "web_search", per: 1_000, rate: 10.0}
        ]
      }
    }

    usage = %{tool_usage: %{web_search: %{count: 2, unit: "call"}}}
    assert {:ok, charge} = Billing.calculate(ReqLLM.Usage.normalize(usage), model)
    assert charge.total == 0.02
  end

  test "processing and regional modifiers target selected rates exactly once" do
    model = ReqLLM.model!("openai:gpt-6-sol")
    usage = %{input_tokens: 272_001, output_tokens: 100_000, cached_tokens: 20_000}

    assert {:ok, standard} =
             Billing.calculate(usage, model,
               api: "responses",
               service_tier: "default",
               regional_processing: false
             )

    assert {:ok, flex} =
             Billing.calculate(usage, model,
               api: "responses",
               service_tier: "flex",
               regional_processing: true
             )

    assert_in_delta flex.total, standard.total * 0.5 * 1.1, 0.000002
    assert {:ok, nil} = Billing.calculate(usage, model, %{api: "responses"})
    assert {:ok, nil} = Billing.calculate(usage, model, %{api: "responses", service_tier: "auto"})
  end

  test "xAI long-context rate begins at exactly 200,000 prompt tokens" do
    model = ReqLLM.model!("xai:grok-4.7")
    context = %{service_tier: "standard", base_url: "https://api.x.ai/v1"}

    assert {:ok, short} =
             Billing.calculate(%{input_tokens: 199_999, output_tokens: 1_000}, model, context)

    assert short.total == 0.405998
    assert Enum.any?(short.line_items, &(&1.id == "token.input"))

    assert {:ok, long} =
             Billing.calculate(%{input_tokens: 200_000, output_tokens: 1_000}, model, context)

    assert long.total == 0.812
    assert Enum.any?(long.line_items, &(&1.id == "token.input.long_context"))
  end

  test "derived cache rate is resolved before token-wide modifiers" do
    model = ReqLLM.model!("anthropic:claude-fable-5-1")

    usage = %{
      input_tokens: 1_000_000,
      output_tokens: 1_000_000,
      cache_creation_tokens: 10_000,
      input_includes_cached: false
    }

    assert {:ok, charge} =
             Billing.calculate(usage, model,
               api: "batch",
               cache_ttl: "1h",
               inference_geo: "us"
             )

    write = Enum.find(charge.line_items, &(&1.id == "token.cache_write.1h"))
    assert write.rate == 11.0
    assert write.count == 10_000
    assert write.cost == 0.11
    assert {:ok, nil} = Billing.calculate(usage, model, %{api: "batch", inference_geo: "us"})
  end

  test "derived rates preserve the base unit price when their denominator differs" do
    model = %LLMDB.Model{
      provider: :test,
      id: "derived-units",
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", rate: 2.0, per: 1_000_000},
          %{
            id: "token.cache_read",
            kind: "token",
            derives_from: "token.input",
            multiplier: 0.5,
            per: 1_000
          },
          %{id: "token.output", kind: "token", rate: 1.0, per: 1_000_000}
        ]
      }
    }

    assert {:ok, charge} =
             Billing.calculate(
               %{input_tokens: 1_000, output_tokens: 0, cached_tokens: 500},
               model
             )

    assert charge.total == 0.0015
    assert Enum.find(charge.line_items, &(&1.id == "token.cache_read")).rate == 0.001
  end

  test "a derived rate can use another derived rate" do
    model =
      ReqLLM.model!(%{
        provider: :openai,
        id: "custom-rate-chain",
        pricing: %{
          components: [
            %{id: "token.input", kind: "token", rate: 2.0, per: 1_000_000},
            %{
              id: "token.cache_read",
              kind: "token",
              derives_from: "token.input",
              multiplier: 0.5,
              per: 1_000
            },
            %{
              id: "token.cache_write",
              kind: "token",
              derives_from: "token.cache_read",
              multiplier: 3.0,
              per: 10_000
            },
            %{id: "token.output", kind: "token", rate: 1.0, per: 1_000_000}
          ]
        }
      })

    usage = %{input_tokens: 1_000_000, output_tokens: 0, cache_write_tokens: 500_000}

    assert {:ok, %{total: 2.5, line_items: items}} = Billing.calculate(usage, model)

    assert %{rate: 0.03, per: 10_000, cost: 1.5} =
             write =
             Enum.find(items, &(&1.id == "token.cache_write"))

    assert write.rate_inputs == %{rate: 2.0, per: 1_000_000, multipliers: [0.5, 3.0]}
  end

  test "a cycle of derived rates yields no cost" do
    model = %LLMDB.Model{
      provider: :test,
      id: "cyclic-rates",
      pricing: %{
        components: [
          %{id: "token.input", kind: "token", derives_from: "token.output", multiplier: 2.0},
          %{id: "token.output", kind: "token", derives_from: "token.input", multiplier: 0.5}
        ]
      }
    }

    assert {:ok, nil} = Billing.calculate(%{input_tokens: 10, output_tokens: 1}, model)
  end

  test "line items keep the inputs that priced them" do
    model = %LLMDB.Model{
      provider: :test,
      id: "line-item-inputs",
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", rate: 2.0, per: 1_000_000},
          %{
            id: "token.cache_read",
            kind: "token",
            derives_from: "token.input",
            multiplier: 0.5,
            per: 1_000_000
          },
          %{id: "token.output", kind: "token", rate: 8.0, per: 1_000_000},
          %{
            id: "pricing.priority",
            kind: "other",
            applies_to: ["token.output"],
            applies_when: %{service_tier: "priority"},
            multiplier: 1.5
          }
        ]
      }
    }

    usage = %{input_tokens: 1_000, output_tokens: 100, cached_tokens: 400}

    assert {:ok, charge} = Billing.calculate(usage, model, %{service_tier: "priority"})

    assert %{
             "token.input" => %{meter: "input", unit: "token", count: 600} = input,
             "token.output" => %{meter: "output", unit: "token", count: 100} = output,
             "token.cache_read" => %{meter: "cache_read", unit: "token", count: 400} = cached
           } = Map.new(charge.line_items, &{&1.id, &1})

    assert length(charge.line_items) == 3
    assert charge.model == %{provider: :test, id: "line-item-inputs"}

    assert input.rate_inputs == %{rate: 2.0, per: 1_000_000, multipliers: []}
    assert output.rate_inputs == %{rate: 8.0, per: 1_000_000, multipliers: [1.5]}
    assert output.rate == 12.0
    assert cached.rate_inputs == %{rate: 2.0, per: 1_000_000, multipliers: [0.5]}

    for item <- charge.line_items do
      assert item.pricing_context == %{service_tier: "priority"}
    end
  end

  test "line items record only the context facts that a pricing condition reads" do
    model = %LLMDB.Model{
      provider: :test,
      id: "priced-facts",
      pricing: %{
        currency: "USD",
        components: [
          %{id: "token.input", kind: "token", rate: 2.0, per: 1_000_000},
          %{id: "token.output", kind: "token", rate: 8.0, per: 1_000_000},
          %{
            id: "pricing.fast",
            kind: "other",
            applies_to: ["token.*"],
            applies_when: %{request_body: %{speed: "fast"}, input_tokens: %{gt: 100}},
            multiplier: 2.0
          },
          %{
            id: "pricing.has_request",
            kind: "other",
            applies_to: ["token.*"],
            applies_when: %{request_body: true, encoded_body: true},
            multiplier: 1.5
          }
        ]
      }
    }

    context = %{
      service_tier: "default",
      encoded_body: "private encoded prompt",
      request_body: %{speed: "fast", messages: [%{role: "user", content: "private prompt"}]}
    }

    assert {:ok, charge} =
             Billing.calculate(%{input_tokens: 1_000, output_tokens: 10}, model, context)

    for item <- charge.line_items do
      assert item.pricing_context == %{request_body: %{speed: "fast"}, input_tokens: 1_000}
      assert item.rate_inputs.multipliers == [2.0, 1.5]
    end

    refute inspect(charge) =~ "private prompt"
    refute inspect(charge) =~ "private encoded prompt"
  end

  test "mixed cache write durations are charged through disjoint groups" do
    model = ReqLLM.model!("anthropic:claude-fable-5-1")

    usage =
      ReqLLM.Usage.normalize(%{
        input_tokens: 1_000_000,
        output_tokens: 0,
        cache_creation_input_tokens: 10_000,
        cache_creation: %{ephemeral_5m_input_tokens: 4_000, ephemeral_1h_input_tokens: 6_000},
        input_includes_cached: false
      })

    assert usage.cache_write_tokens_by_ttl == %{"5m" => 4_000, "1h" => 6_000}

    context = %{"cache_ttl" => "1h", api: "chat", inference_geo: "global"}
    assert {:ok, charge} = Billing.calculate(usage, model, context)

    writes = Enum.filter(charge.line_items, &String.starts_with?(&1.id, "token.cache_write"))

    assert Map.new(writes, &{&1.id, {&1.cost, &1.pricing_context.cache_ttl}}) == %{
             "token.cache_write" => {0.05, "5m"},
             "token.cache_write.1h" => {0.12, "1h"}
           }

    assert charge.total == 10.17

    incomplete = %{usage | cache_write_tokens_by_ttl: %{"5m" => 4_000}}

    assert {:ok, nil} =
             Billing.calculate(incomplete, model, %{api: "chat", inference_geo: "global"})
  end

  test "output-only stream usage preserves previously reported cache write tariffs" do
    model = ReqLLM.model!("anthropic:claude-fable-5-1")

    start =
      ReqLLM.Usage.normalize(%{
        input_tokens: 1_000_000,
        output_tokens: 0,
        cache_creation_input_tokens: 10_000,
        cache_creation: %{ephemeral_5m_input_tokens: 4_000, ephemeral_1h_input_tokens: 6_000},
        input_includes_cached: false
      })

    delta =
      ReqLLM.Usage.normalize(%{output_tokens: 1_000, input_includes_cached: false})

    priced =
      start
      |> ReqLLM.Usage.merge(delta)
      |> Cost.apply(model, pricing_context: %{api: "chat", inference_geo: "global"})

    assert priced.cache_write_tokens_by_ttl == %{"5m" => 4_000, "1h" => 6_000}
    assert priced.pricing.status == :priced
    assert priced.total_cost == 10.22

    writes = Enum.filter(priced.cost.line_items, &String.starts_with?(&1.id, "token.cache_write"))
    assert Enum.map(writes, & &1.cost) |> Enum.sort() == [0.05, 0.12]
  end

  test "time-dependent tariffs need a confirmed period", %{deepseek: model} do
    usage = %{input_tokens: 1_000_000, output_tokens: 1_000_000}

    assert {:ok, nil} = Billing.calculate(usage, model)
    assert {:ok, off_peak} = Billing.calculate(usage, model, %{pricing_period: "off_peak"})
    assert {:ok, peak} = Billing.calculate(usage, model, %{pricing_period: "peak"})
    assert off_peak.total == 0.75
    assert peak.total == 1.5
    assert {:ok, nil} = Billing.calculate(usage, model, %{pricing_period: "unconfirmed"})
  end

  test "Coding Plan credits never populate USD cost fields" do
    context = %{
      billing_product: "coding_plan",
      plan_generation: "token_credits",
      pricing_period: "peak"
    }

    components =
      for {id, rate} <- [{"token.input", 6.9}, {"token.cache_read", 1.7}, {"token.output", 24}] do
        %{
          id: id,
          kind: "token",
          per: 10_000,
          rate: rate,
          applies_when: context,
          charge_scope: "full_request"
        }
      end

    model = %LLMDB.Model{
      provider: :zai_coding_plan,
      id: "glm-5.3",
      pricing: %{currency: "credits", components: components}
    }

    usage = %{input_tokens: 10_000, output_tokens: 10_000, cached_tokens: 2_000}
    assert {:ok, nil} = Billing.calculate(usage, model)
    assert {:ok, credits} = Billing.calculate(usage, model, context)
    assert credits.currency == "credits"
    assert credits.total == 29.86
    refute Map.has_key?(credits, :input_cost)

    priced = usage |> ReqLLM.Usage.normalize() |> Cost.apply(model, pricing_context: context)
    assert priced.pricing == %{status: :priced, currency: "credits", total: 29.86}
    refute Map.has_key?(priced, :total_cost)
    refute Map.has_key?(priced, :input_cost)
  end

  test "Google catalog tiers replace the old local overlay and storage uses its own meter" do
    model = ReqLLM.model!("google:gemini-3.1-pro-preview")
    ids = Enum.map(model.pricing.components, & &1.id)
    refute Enum.any?(ids, &String.ends_with?(&1, ".standard_context"))

    context = %{api: "generate_content", service_tier: "standard", cache_type: "explicit"}
    usage = %{input_tokens: 200_000, output_tokens: 100_000, cache_storage_token_hours: 500_000}

    assert {:ok, cost} = Billing.calculate(usage, model, context)
    assert cost.total == 3.85
    assert Enum.find(cost.line_items, &(&1.id == "storage.cache")).cost == 2.25

    assert {:ok, nil} =
             Billing.calculate(Map.delete(usage, :cache_storage_token_hours), model, context)
  end

  test "unknown usage, incomplete bands, and unsupported modifiers have no numeric charge" do
    model = %LLMDB.Model{
      provider: :test,
      id: "banded",
      pricing: %{
        currency: "USD",
        components: [
          %{
            id: "token.input",
            kind: "token",
            per: 1_000_000,
            rate: 1.0,
            applies_when: %{input_tokens: %{lte: 100}}
          },
          %{id: "token.output", kind: "token", per: 1_000_000, rate: 2.0},
          %{
            id: "pricing.special",
            kind: "other",
            applies_to: ["token.*.unsupported"],
            applies_when: %{service_tier: "special"},
            multiplier: 1.1
          }
        ]
      }
    }

    assert {:ok, nil} = Billing.calculate(%{output_tokens: 5}, model)
    assert {:ok, nil} = Billing.calculate(%{input_tokens: 5, output_tokens: 5}, model, [:bad])

    nil_input = ReqLLM.Usage.normalize(%{input_tokens: nil, output_tokens: 5})
    assert {:ok, nil} = Billing.calculate(nil_input, model)
    assert {:ok, nil} = Billing.calculate(%{input_tokens: 50.5, output_tokens: 5}, model)

    assert {:ok, nil} =
             Billing.calculate(%{input_tokens: 101, output_tokens: 5}, model, %{
               service_tier: "standard"
             })

    assert {:ok, nil} =
             Billing.calculate(%{input_tokens: 50, output_tokens: 5}, model, %{
               service_tier: "special"
             })
  end

  test "an unresolved storage modifier cannot be skipped for a storage-only charge" do
    model = %LLMDB.Model{
      provider: :test,
      id: "storage-only",
      pricing: %{
        currency: "USD",
        components: [
          %{
            id: "storage.cache",
            kind: "storage",
            meter: "cache_storage_token_hours",
            per: 1_000_000,
            rate: 2.0
          },
          %{
            id: "pricing.storage_region",
            kind: "other",
            applies_to: ["storage.cache"],
            applies_when: %{region: "us"},
            multiplier: 1.5
          }
        ]
      }
    }

    usage = %{input_tokens: 0, output_tokens: 0, cache_storage_token_hours: 1_000_000}
    assert {:ok, nil} = Billing.calculate(usage, model)
    assert {:ok, priced} = Billing.calculate(usage, model, %{region: "us"})
    assert priced.total == 3.0
  end

  test "MiniMax requires a provider-confirmed context band" do
    model = ReqLLM.model!("minimax:MiniMax-M3")
    usage = %{input_tokens: 1_000_000, output_tokens: 1_000_000}

    assert {:ok, nil} = Billing.calculate(usage, model, %{service_tier: "standard"})

    assert {:ok, charge} =
             Billing.calculate(usage, model, %{context_tier: "gt_512k", service_tier: "priority"})

    assert charge.total == 4.5
  end

  test "an unpriced gateway route does not inherit a first-party charge" do
    gateway = %LLMDB.Model{provider: :openrouter, id: "openai/gpt-6-sol", pricing: nil}
    usage = %{input_tokens: 100_000, output_tokens: 10_000}

    assert {:ok, nil} =
             Billing.calculate(usage, gateway, %{
               api: "responses",
               service_tier: "default",
               regional_processing: false
             })

    assert %{pricing: %{status: :unknown}} =
             usage |> ReqLLM.Usage.normalize() |> Cost.apply(gateway)
  end

  test "ordinary response uses the caller's confirmed period", %{deepseek: model} do
    body = %{"usage" => %{"prompt_tokens" => 1_000_000, "completion_tokens" => 1_000_000}}

    request =
      Request.new(
        method: :post,
        url: "https://api.deepseek.com/chat/completions",
        options: %{adapter: fn _req -> ReqLLM.HTTP.Test.json(body) end},
        private: %{req_llm_model: model, req_llm_pricing_context: %{pricing_period: "peak"}}
      )

    {:ok, priced} = Runtime.execute_prepared(request, :infinity, &{:ok, &1})
    assert priced.private.req_llm.usage.pricing == %{status: :priced, currency: "USD", total: 1.5}
    assert priced.private.req_llm.usage.total_cost == 1.5

    {:ok, unknown} =
      request
      |> Request.put_private(:req_llm_pricing_context, nil)
      |> Runtime.execute_prepared(:infinity, &{:ok, &1})

    assert unknown.private.req_llm.usage.pricing.status == :unknown
    refute Map.has_key?(unknown.private.req_llm.usage, :total_cost)
  end

  test "streaming metadata prices merged usage with the confirmed period", %{deepseek: model} do
    server = start_server(model: model, pricing_context: %{pricing_period: "peak"})
    _task = mock_http_task(server)

    for usage <- [%{"prompt_tokens" => 1_000_000}, %{"completion_tokens" => 1_000_000}] do
      payload = Jason.encode!(%{"usage" => usage})
      assert :ok = StreamServer.http_event(server, {:data, "data: #{payload}\n\n"})
    end

    assert :ok = StreamServer.http_event(server, :done)
    assert {:ok, metadata} = StreamServer.await_metadata(server, 500)
    assert metadata.usage.pricing == %{status: :priced, currency: "USD", total: 1.5}
    assert metadata.usage.total_cost == 1.5
    StreamServer.cancel(server)
  end

  test "a later stream usage update cannot erase an earlier invalid cache count" do
    model = ReqLLM.model!("openai:gpt-4o")

    invalid =
      ReqLLM.Usage.normalize(%{
        input_tokens: 100,
        output_tokens: 10,
        cached_tokens: 150
      })

    valid =
      ReqLLM.Usage.normalize(%{
        input_tokens: 100,
        output_tokens: 10,
        cached_tokens: 50
      })

    merged = ReqLLM.Usage.merge(invalid, valid)
    assert merged.billing_usage_complete == false
    assert %{pricing: %{status: :unknown}} = Cost.apply(merged, model)
  end
end

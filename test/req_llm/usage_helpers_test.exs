defmodule ReqLLM.UsageHelpersTest do
  use ExUnit.Case, async: true

  describe "ReqLLM.Usage.Tool" do
    test "build defaults to call unit" do
      assert ReqLLM.Usage.Tool.build(:web_search, 2) == %{web_search: %{count: 2, unit: :call}}
    end

    test "count respects unit matching" do
      usage = %{tool_usage: %{web_search: %{count: 3, unit: "query"}}}

      assert ReqLLM.Usage.Tool.count(usage, :web_search, :query) == 3
      assert ReqLLM.Usage.Tool.count(usage, :web_search, :call) == 0
    end
  end

  describe "ReqLLM.Usage.Image" do
    test "counts inline image parts" do
      parts = [
        %{"inlineData" => %{"mimeType" => "image/png", "data" => "AAA"}},
        %{"inlineData" => %{"mimeType" => "text/plain", "data" => "BBB"}},
        %{"inline_data" => %{"mime_type" => "image/jpeg", "data" => "CCC"}}
      ]

      assert ReqLLM.Usage.Image.count_inline_parts(parts) == 2
    end
  end

  describe "ReqLLM.Usage" do
    test "normalizes provider usage maps with canonical and alias keys" do
      usage =
        ReqLLM.Usage.normalize(%{
          "prompt_tokens" => 10,
          "completion_tokens" => 5
        })

      assert usage.input_tokens == 10
      assert usage.output_tokens == 5
      assert usage.total_tokens == 15
      assert usage.tool_use_input_tokens == 0
      assert usage.input == 10
      assert usage.output == 5
    end

    test "normalizes tool-use input tokens and includes them in derived totals" do
      usage =
        ReqLLM.Usage.normalize(%{
          "promptTokenCount" => 31,
          "candidatesTokenCount" => 73,
          "toolUsePromptTokenCount" => "73",
          input_tokens: 31,
          output_tokens: 150
        })

      assert usage.input_tokens == 31
      assert usage.output_tokens == 150
      assert usage.tool_use_input_tokens == 73
      assert usage.total_tokens == 254
      assert ReqLLM.Usage.normalize(usage) == usage
    end

    test "keeps malformed tool-use input tokens visible and marks usage incomplete" do
      usage =
        ReqLLM.Usage.normalize(%{
          input_tokens: 31,
          output_tokens: 150,
          tool_use_input_tokens: "invalid"
        })

      assert usage.tool_use_input_tokens == "invalid"
      assert usage.total_tokens == nil
      assert usage.billing_usage_complete == false
      assert ReqLLM.Usage.normalize(usage) == usage
    end

    test "preserves explicit total_tokens when provided" do
      usage =
        ReqLLM.Usage.normalize(%{
          input_tokens: 4,
          output_tokens: 6,
          total_tokens: 100
        })

      assert usage.input_tokens == 4
      assert usage.output_tokens == 6
      assert usage.total_tokens == 100
      assert usage.input == 4
      assert usage.output == 6
    end

    test "preserves OpenAI cache writes across normalization" do
      usage_maps = [
        %{
          input_tokens: 2_000,
          output_tokens: 10,
          cache_creation_tokens: 800
        },
        %{
          "prompt_tokens" => 2_000,
          "completion_tokens" => 10,
          "prompt_tokens_details" => %{"cache_write_tokens" => 800}
        },
        %{
          "input_tokens" => 2_000,
          "output_tokens" => 10,
          "input_tokens_details" => %{"cache_write_tokens" => 800}
        }
      ]

      for usage_map <- usage_maps do
        normalized = ReqLLM.Usage.normalize(usage_map)
        renormalized = ReqLLM.Usage.normalize(normalized)

        assert normalized.cache_creation == 800
        assert normalized.cache_creation_tokens == 800
        assert renormalized.cache_creation == 800
        assert renormalized.cache_creation_tokens == 800
      end
    end

    test "returns zeroed canonical and alias keys for non-map values" do
      for input <- [nil, false, 0, "invalid", [], [:invalid]] do
        usage = ReqLLM.Usage.normalize(input)

        assert usage == %{
                 input_tokens: 0,
                 output_tokens: 0,
                 total_tokens: 0,
                 input: 0,
                 output: 0,
                 cache_read_tokens: 0,
                 cache_write_tokens: 0,
                 cached_tokens: 0,
                 tool_use_input_tokens: 0,
                 cache_creation_tokens: 0,
                 input_includes_cached: true
               }

        assert ReqLLM.Usage.normalize(usage).input_includes_cached == true
      end
    end

    test "zero resets numeric-string counters and keeps non-counter metadata" do
      usage =
        ReqLLM.Usage.zero(%{
          "output_tokens" => "150",
          input_tokens: "31",
          tool_use_input_tokens: "73",
          provider_id: "123",
          prompt_tokens_details: %{"cached_tokens" => "12"}
        })

      assert usage.input_tokens == 0
      assert usage.tool_use_input_tokens == 0
      assert usage["output_tokens"] == 0
      assert usage.prompt_tokens_details["cached_tokens"] == 0
      assert usage.provider_id == "123"
    end

    test "zero removes provider-reported accounting from application-cache hits" do
      for key <- [:provider_cost, "provider_cost"] do
        usage =
          %{input_tokens: 31, output_tokens: 12, total_cost: 0.0042}
          |> Map.put(key, %{cost: 0.0042, byok: false, upstream_cost: nil})
          |> ReqLLM.Usage.zero()

        assert usage.total_cost == 0
        refute Map.has_key?(usage, :provider_cost)
        refute Map.has_key?(usage, "provider_cost")
      end
    end

    test "empty usage defaults to input that includes cached tokens" do
      usage = ReqLLM.Usage.normalize(%{})

      assert usage.input_includes_cached == true
      assert usage.input_tokens == 0
      assert usage.total_tokens == 0
    end

    test "provider cache counts retain their input and derived total rules" do
      cases = [
        {%{
           "input_tokens" => 4,
           "output_tokens" => 51,
           "cache_read_input_tokens" => 1272,
           "cache_creation_input_tokens" => 276
         }, false, 4, 55},
        {%{
           "prompt_tokens" => 1552,
           "completion_tokens" => 51,
           "prompt_tokens_details" => %{"cached_tokens" => 1272, "cache_write_tokens" => 276}
         }, true, 1552, 1603}
      ]

      for {raw, includes_cached, input, total} <- cases do
        usage = ReqLLM.Usage.normalize(raw)

        assert usage.input_includes_cached == includes_cached
        assert usage.input_tokens == input
        assert usage.output_tokens == 51
        assert usage.cache_read_tokens == 1272
        assert usage.cache_write_tokens == 276
        assert usage.total_tokens == total
        assert ReqLLM.Usage.normalize(usage) == usage

        explicit_total = raw |> Map.put("total_tokens", 1603) |> ReqLLM.Usage.normalize()

        assert explicit_total.total_tokens == 1603
        assert explicit_total.input_tokens == input
        assert explicit_total.input_includes_cached == includes_cached
      end
    end

    test "normalize handles mixed, missing, and malformed counters safely" do
      usage =
        ReqLLM.Usage.normalize(%{
          "prompt_tokens" => "bad",
          "total_tokens" => "unknown",
          "prompt_tokens_details" => %{"cached_tokens" => "2"}
        })

      assert usage.input_tokens == "bad"
      assert usage.output_tokens == 0
      assert usage.total_tokens == "unknown"
      assert usage.cached_tokens == 0
    end

    test "normalize derives a total when only the explicit total is malformed" do
      usage =
        ReqLLM.Usage.normalize(%{
          "prompt_tokens" => "3",
          "completion_tokens" => 1,
          "total_tokens" => "unknown"
        })

      assert usage.input_tokens == 3
      assert usage.output_tokens == 1
      assert usage.total_tokens == 4
    end

    test "merge takes max of numeric fields" do
      message_start = %{input_tokens: 1500, output_tokens: 1, total_tokens: 1501}
      message_delta = %{input_tokens: 0, output_tokens: 393, total_tokens: 393}

      merged = ReqLLM.Usage.merge(message_start, message_delta)

      assert merged.input_tokens == 1500
      assert merged.output_tokens == 393
      assert merged.total_tokens == 1893
    end

    test "merge preserves tool-use input tokens and provider totals" do
      merged =
        ReqLLM.Usage.merge(
          %{input_tokens: 31, output_tokens: 0, total_tokens: 31},
          %{
            input_tokens: 31,
            output_tokens: 150,
            tool_use_input_tokens: "73",
            total_tokens: 260
          }
        )

      assert merged.input_tokens == 31
      assert merged.output_tokens == 150
      assert merged.tool_use_input_tokens == 73
      assert merged.total_tokens == 260
    end

    test "merge keeps cache durations across missing, empty and partial updates" do
      initial =
        ReqLLM.Usage.normalize(%{
          input_tokens: 100,
          output_tokens: 0,
          cache_creation_tokens: 30,
          cache_write_tokens_by_ttl: %{"5m" => "10", "1h" => "20"},
          input_includes_cached: false
        })

      merged =
        Enum.reduce(
          [
            %{output_tokens: 1},
            %{output_tokens: 2, cache_write_tokens_by_ttl: %{}},
            %{output_tokens: 3, cache_write_tokens_by_ttl: %{"5m" => "9"}}
          ],
          initial,
          fn update, usage ->
            normalized = ReqLLM.Usage.normalize(Map.put(update, :input_includes_cached, false))
            ReqLLM.Usage.merge(usage, normalized)
          end
        )

      assert merged.cache_write_tokens_by_ttl == %{"5m" => 10, "1h" => 20}
      assert merged.cache_write_tokens == 30
      assert merged.output_tokens == 3
      assert merged.billing_usage_complete
    end

    test "merge handles cumulative usage from later events" do
      message_start = %{input_tokens: 2679, output_tokens: 3, total_tokens: 2682}
      message_delta = %{input_tokens: 10_682, output_tokens: 510, total_tokens: 11_192}

      merged = ReqLLM.Usage.merge(message_start, message_delta)

      assert merged.input_tokens == 10_682
      assert merged.output_tokens == 510
      assert merged.total_tokens == 11_192
    end

    test "merge preserves non-zero values when later event has zeros" do
      message_start = %{
        input_tokens: 1500,
        output_tokens: 0,
        total_tokens: 1500,
        cached_tokens: 0,
        cache_creation_tokens: 12_000
      }

      message_delta = %{
        input_tokens: 0,
        output_tokens: 393,
        total_tokens: 393,
        cached_tokens: 0,
        cache_creation_tokens: 0
      }

      merged = ReqLLM.Usage.merge(message_start, message_delta)

      assert merged.input_tokens == 1500
      assert merged.output_tokens == 393
      assert merged.total_tokens == 1893
      assert merged.cache_creation_tokens == 12_000
    end

    test "merge adds keys only present in incoming map" do
      existing = %{input_tokens: 10}
      incoming = %{input_tokens: 0, output_tokens: 5}

      merged = ReqLLM.Usage.merge(existing, incoming)

      assert merged.input_tokens == 10
      assert merged.output_tokens == 5
    end

    test "merge keeps a cache count any event reported, and a fact only one side has" do
      first = %{usage_reported: %{input: true, output: false, cache_read: false}}

      later = %{
        usage_reported: %{input: true, output: true, cache_read: true, cache_write: false}
      }

      assert ReqLLM.Usage.merge(first, later).usage_reported ==
               %{input: true, output: true, cache_read: true, cache_write: false}

      assert ReqLLM.Usage.merge(later, first).usage_reported ==
               %{input: true, output: true, cache_read: true, cache_write: false}

      without = %{usage_reported: %{input: true, output: true}}

      assert ReqLLM.Usage.merge(without, first).usage_reported ==
               %{input: true, output: true, cache_read: false}
    end

    test "merge normalizes numeric-string counters" do
      merged =
        ReqLLM.Usage.merge(%{}, %{
          input_tokens: "3",
          output_tokens: "1",
          total_tokens: "4"
        })

      assert merged.input_tokens == 3
      assert merged.output_tokens == 1
      assert merged.total_tokens == 4
      assert merged.input == 3
      assert merged.output == 1
    end

    test "merge normalizes mixed numeric and string counters" do
      merged =
        ReqLLM.Usage.merge(
          %{input_tokens: 2, output_tokens: "1"},
          %{input_tokens: "3", output_tokens: 2, total_tokens: "5"}
        )

      assert merged.input_tokens == 3
      assert merged.output_tokens == 2
      assert merged.total_tokens == 5
    end

    test "merge preserves explicit zeros and cumulative maxima from one model call" do
      merged =
        Enum.reduce(
          [
            %{input_tokens: "0", output_tokens: "0", total_tokens: "0"},
            %{input_tokens: "8", output_tokens: "4", total_tokens: "12"},
            %{input_tokens: "3", output_tokens: "1", total_tokens: "4"}
          ],
          %{},
          &ReqLLM.Usage.merge(&2, &1)
        )

      assert merged.input_tokens == 8
      assert merged.output_tokens == 4
      assert merged.total_tokens == 12
    end

    test "merge keeps the largest numeric compute unit count" do
      merged =
        ReqLLM.Usage.merge(
          %{compute_units: "2", billing_usage_complete: false},
          %{compute_units: 5, billing_usage_complete: false}
        )

      assert merged.compute_units == 5
      refute merged.billing_usage_complete
    end

    test "callers can add usage from separate model calls" do
      calls = [
        ReqLLM.Usage.merge(%{}, %{input_tokens: "3", output_tokens: "1"}),
        ReqLLM.Usage.merge(%{}, %{input_tokens: "2", output_tokens: "4"})
      ]

      total = Enum.sum(Enum.map(calls, & &1.total_tokens))

      assert total == 10
    end

    test "merge keeps malformed counters visible and out of arithmetic" do
      merged =
        ReqLLM.Usage.merge(%{}, %{
          input_tokens: "not-a-number",
          output_tokens: 1,
          total_tokens: "unknown"
        })

      assert merged.input_tokens == "not-a-number"
      assert merged.output_tokens == 1
      assert merged.total_tokens == "unknown"
      assert merged.input == "not-a-number"
      assert merged.output == 1
    end

    test "malformed or missing counters do not replace valid cumulative values" do
      merged =
        ReqLLM.Usage.merge(
          %{input_tokens: 8, output_tokens: 4, total_tokens: 12},
          %{input_tokens: "bad", output_tokens: nil}
        )

      assert merged.input_tokens == 8
      assert merged.output_tokens == 4
      assert merged.total_tokens == 12
    end
  end

  describe "ReqLLM.Pricing" do
    test "resolves tool unit from pricing components" do
      model = %LLMDB.Model{
        id: "m1",
        provider: :test,
        pricing: %{components: [%{kind: :tool, tool: "web_search", unit: "query"}]}
      }

      assert ReqLLM.Pricing.tool_unit(model, :web_search) == "query"
    end
  end
end

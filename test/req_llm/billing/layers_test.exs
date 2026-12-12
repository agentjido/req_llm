defmodule ReqLLM.Billing.LayersTest do
  use ExUnit.Case, async: true
  alias ReqLLM.Test.Billing.{Audit, Reference, Run, Samples, UsageFixture}

  @moduletag :billing

  for sample <- Samples.all(), Samples.selected?(sample) do
    @tag billing_case: sample.case_id, billing_layer: "capture", model: sample.model
    test "#{sample.case_id}: raw provider fields survive transcript storage" do
      sample = unquote(Macro.escape(sample))
      raw = sample |> Samples.transcript() |> ReqLLM.Test.Transcript.to_map()
      assert raw["response"]["body"] == sample.body
      assert raw["captured_at"] != nil
      assert Reference.response_body(raw) == sample.body
    end

    @tag billing_case: sample.case_id, billing_layer: "pricing", model: sample.model
    test "#{sample.case_id}: independent reference matches hand arithmetic and native pricing" do
      sample = unquote(Macro.escape(sample))
      reference = Samples.reference(sample)

      if sample.expected == "unknown" do
        assert reference["status"] == "unknown"
      else
        assert reference["total"] == sample.expected
      end

      usage = Samples.buffered(sample).usage |> Run.stringify()
      assert Audit.compare(reference, usage)["status"] == "passed"
    end

    @tag billing_case: sample.case_id, billing_layer: "normalization", model: sample.model
    test "#{sample.case_id}: normalized input and output preserve supplier counts" do
      sample = unquote(Macro.escape(sample))
      normalized = ReqLLM.Usage.normalize(Samples.buffered(sample).usage)
      assert_counts(normalized, sample)
    end

    if sample.case_id != "compact_unknown" do
      @tag billing_case: sample.case_id, billing_layer: "pipeline", model: sample.model
      test "#{sample.case_id}: split and batched source events give the buffered price" do
        Process.flag(:trap_exit, true)
        sample = unquote(Macro.escape(sample))
        model = ReqLLM.model!(sample.model)
        buffered = Samples.buffered(sample)

        provider =
          if model.provider == :openai,
            do: ReqLLM.Providers.OpenAI,
            else: ReqLLM.Providers.Anthropic

        messages = event_chunks(sample)

        for chunks <- [[Enum.join(messages)], messages] do
          assert {:ok, metadata} =
                   UsageFixture.replay(provider, model, sample.request["url"], chunks)

          assert_counts(metadata.usage, sample)
          assert metadata.usage.pricing == buffered.usage.pricing
          assert metadata.usage[:total_cost] == buffered.usage[:total_cost]
        end
      end
    end
  end

  defp event_chunks(sample) do
    Enum.map(Samples.events(sample), &"data: #{Jason.encode!(&1)}\n\n")
  end

  defp assert_counts(usage, sample) do
    assert usage.input_tokens == sample.body["usage"]["input_tokens"]
    assert usage.output_tokens == sample.body["usage"]["output_tokens"]

    if sample.case_id in ["cache_5m", "cache_1h", "mixed_cache_ttl"] do
      assert usage.cache_write_tokens == sample.body["usage"]["cache_creation_input_tokens"]
      assert usage.cache_write_tokens_by_ttl == cache_groups(sample.case_id)
    end
  end

  defp cache_groups("cache_5m"), do: %{"5m" => 4000, "1h" => 0}
  defp cache_groups("cache_1h"), do: %{"5m" => 0, "1h" => 4000}
  defp cache_groups("mixed_cache_ttl"), do: %{"5m" => 4000, "1h" => 6000}

  @tag billing_case: "returned_service_tier", billing_layer: "adversarial"
  test "invalid returned tiers cannot become a known bill" do
    sample = Samples.sample("returned_service_tier", "openai:gpt-6-luna")

    for invalid <- [nil, false, "auto", [], %{}] do
      changed = %{sample | body: Map.put(sample.body, "service_tier", invalid)}
      assert Samples.reference(changed)["status"] == "unknown"
      assert Samples.buffered(changed).usage.pricing.status == :unknown
    end
  end

  @tag billing_case: "mixed_cache_ttl", billing_layer: "adversarial"
  test "incomplete duration maps remain unpriced through stream merges" do
    sample = Samples.sample("mixed_cache_ttl", "anthropic:claude-haiku-4-5-20251001")

    Process.flag(:trap_exit, true)
    model = ReqLLM.model!(sample.model)

    for groups <- [%{}, %{"ephemeral_5m_input_tokens" => 4000}, "invalid"] do
      changed = %{sample | body: put_in(sample.body, ["usage", "cache_creation"], groups)}
      assert Samples.reference(changed)["status"] == "unknown"
      assert Samples.buffered(changed).usage.pricing.status == :unknown
      chunks = event_chunks(changed)

      assert {:ok, metadata} =
               UsageFixture.replay(
                 ReqLLM.Providers.Anthropic,
                 model,
                 sample.request["url"],
                 chunks
               )

      assert metadata.usage.pricing.status == :unknown
      refute Map.has_key?(metadata.usage, :total_cost)
    end
  end

  @tag billing_case: "basic_usage", billing_layer: "adversarial"
  test "a malformed later counter cannot keep an earlier stream price" do
    model = ReqLLM.model!("openai:gpt-6-luna")
    initial = ReqLLM.Usage.normalize(%{input_tokens: 100, output_tokens: 10})
    incoming = ReqLLM.Usage.normalize(%{input_tokens: false, output_tokens: 12})
    merged = ReqLLM.Usage.merge(initial, incoming)
    context = %{api: "responses", service_tier: "default", regional_processing: false}

    assert ReqLLM.Usage.Cost.apply(merged, model, pricing_context: context).pricing.status ==
             :unknown
  end
end

defmodule ReqLLM.UsageMergeTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Usage

  describe "normalize/1" do
    test "derives the total from input, output and tool-use input tokens" do
      usage = Usage.normalize(%{input_tokens: 3, output_tokens: 4, tool_use_input_tokens: 2})

      assert usage.total_tokens == 9
    end
  end

  describe "merge/2 counters" do
    test "keeps the valid counter when the other side is malformed or missing" do
      merged = Usage.merge(%{input_tokens: "bad"}, %{input_tokens: 5})
      assert merged.input_tokens == 5

      merged = Usage.merge(%{input_tokens: 5}, %{input_tokens: nil})
      assert merged.input_tokens == 5

      merged = Usage.merge(%{output_tokens: "bad"}, %{output_tokens: "worse"})
      assert merged.output_tokens == "worse"
    end
  end

  describe "merge/2 cache_write_tokens_by_ttl" do
    test "takes the maximum per TTL and keeps earlier values for nil updates" do
      existing = %{cache_write_tokens_by_ttl: %{"5m" => 10, "1h" => 4, "30m" => 2}}
      incoming = %{cache_write_tokens_by_ttl: %{"5m" => 7, "1h" => nil, "30m" => 3, "1d" => 6}}

      assert Usage.merge(existing, incoming).cache_write_tokens_by_ttl == %{
               "5m" => 10,
               "30m" => 3,
               "1h" => 4,
               "1d" => 6
             }
    end

    test "keeps the valid count per TTL when the other side is malformed" do
      existing = %{cache_write_tokens_by_ttl: %{"1d" => 1, "5m" => "bad", "1h" => "old"}}
      incoming = %{cache_write_tokens_by_ttl: %{"1d" => "x", "5m" => 3, "1h" => nil}}

      assert Usage.merge(existing, incoming).cache_write_tokens_by_ttl == %{
               "1d" => 1,
               "5m" => 3,
               "1h" => "old"
             }
    end

    test "keeps the existing groups when the incoming value is nil" do
      existing = %{cache_write_tokens_by_ttl: %{"5m" => 10}}

      assert Usage.merge(existing, %{cache_write_tokens_by_ttl: nil}).cache_write_tokens_by_ttl ==
               %{"5m" => 10}
    end
  end

  describe "zero/1" do
    test "returns the zero usage map for non-map input" do
      zero = Usage.zero(nil)

      assert zero.input_tokens == 0
      assert zero.output_tokens == 0
      assert zero.total_tokens == 0
    end

    test "zeroes numbers nested inside lists" do
      zero = Usage.zero(%{input_tokens: 5, breakdown: [%{tokens: 3, label: "a"}, 2]})

      assert zero.input_tokens == 0
      assert zero.breakdown == [%{tokens: 0, label: "a"}, 0]
    end
  end
end

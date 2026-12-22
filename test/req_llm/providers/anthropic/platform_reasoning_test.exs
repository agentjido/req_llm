defmodule ReqLLM.Providers.Anthropic.PlatformReasoningTest do
  @moduledoc """
  Tests how PlatformReasoning stores thinking and effort for Claude models in
  `additional_model_request_fields` on third-party platforms.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Anthropic.PlatformReasoning

  @adaptive LLMDB.Model.new!(%{
              provider: :amazon_bedrock,
              id: "anthropic.claude-opus-4-6-v1",
              capabilities: %{
                reasoning: %{
                  enabled: true,
                  thinking: %{types: ["adaptive"]},
                  effort: %{supported: true, values: ["low", "medium", "high", "max"]}
                }
              }
            })

  @budget LLMDB.Model.new!(%{
            provider: :amazon_bedrock,
            id: "anthropic.claude-sonnet-4-5-v1",
            capabilities: %{reasoning: %{enabled: true}}
          })

  describe "add_reasoning_to_additional_fields/3" do
    test "uses a token budget without a model and keeps other fields" do
      opts = [provider_options: [additional_model_request_fields: %{top_k: 5}]]

      assert fields(PlatformReasoning.add_reasoning_to_additional_fields(opts, 4_000)) == %{
               top_k: 5,
               thinking: %{type: "enabled", budget_tokens: 4_000}
             }
    end

    test "uses adaptive thinking for adaptive-only models" do
      opts = PlatformReasoning.add_reasoning_to_additional_fields([], 4_000, @adaptive)

      assert fields(opts) == %{thinking: %{type: "adaptive", display: "summarized"}}
    end
  end

  describe "maybe_add_effort_to_additional_fields/3" do
    test "maps reasoning effort to the adaptive effort value" do
      for {effort, expected} <- [
            {:minimal, "low"},
            {:low, "low"},
            {"high", "high"},
            {:xhigh, "xhigh"},
            {:max, "max"},
            {:default, "medium"}
          ] do
        opts = PlatformReasoning.maybe_add_effort_to_additional_fields([], effort, @adaptive)
        assert fields(opts) == %{output_config: %{effort: expected}}
      end
    end

    test "merges the effort into an existing output_config map" do
      format = %{type: "json_schema", schema: %{}}

      opts =
        PlatformReasoning.maybe_add_effort_to_additional_fields(
          [
            provider_options: [
              additional_model_request_fields: %{output_config: %{format: format}}
            ]
          ],
          :low,
          @adaptive
        )

      assert fields(opts) == %{output_config: %{format: format, effort: "low"}}
    end

    test "replaces an output_config that is not a map" do
      opts =
        PlatformReasoning.maybe_add_effort_to_additional_fields(
          [provider_options: [additional_model_request_fields: %{output_config: "fast"}]],
          :high,
          @adaptive
        )

      assert fields(opts) == %{output_config: %{effort: "high"}}
    end

    test "leaves budget-thinking models unchanged" do
      opts = [max_tokens: 100]
      assert PlatformReasoning.maybe_add_effort_to_additional_fields(opts, :high, @budget) == opts
    end
  end

  describe "move_fields/1" do
    test "merges a keyword output_config with platform output fields" do
      opts = [
        output_config: [effort: "high"],
        provider_options: [
          additional_model_request_fields: %{"output_config" => [{"format", %{type: "text"}}]}
        ]
      ]

      assert fields(PlatformReasoning.move_fields(opts)) == %{
               output_config: %{format: %{type: "text"}, effort: "high"}
             }
    end
  end

  defp fields(opts), do: opts[:provider_options][:additional_model_request_fields]
end

defmodule ReqLLM.Coverage.AmazonBedrock.RuntimeCompatibleTest do
  @moduledoc """
  Record with REQ_LLM_FIXTURES_MODE=record.
  """
  use ExUnit.Case, async: false

  import ReqLLM.Test.Helpers

  @moduletag :coverage
  @moduletag provider: "amazon_bedrock"
  @moduletag timeout: 180_000

  @routes [
    chat_completions: "amazon_bedrock:openai.gpt-oss-120b-1:0",
    responses: "amazon_bedrock:global.openai.gpt-6.1-sol",
    messages: "amazon_bedrock:eu.anthropic.claude-haiku-4-5-20251001-v1:0"
  ]

  @opts [max_tokens: 400, provider_options: [region: "eu-west-1", runtime_api: :compatible]]

  for {route, model} <- @routes do
    @model model

    test "#{route}: generate_text on bedrock-runtime" do
      opts = fixture_opts("runtime_compatible_basic", @opts)

      {:ok, response} = ReqLLM.generate_text(@model, "Say hi in two words.", opts)

      assert ReqLLM.Response.text(response) =~ ~r/\S/
      assert response.usage.output_tokens > 0
    end

    test "#{route}: stream_text on bedrock-runtime" do
      opts = fixture_opts("runtime_compatible_streaming", @opts)

      {:ok, response} = ReqLLM.stream_text(@model, "Say hi in two words.", opts)

      assert ReqLLM.StreamResponse.text(response) =~ ~r/\S/
    end
  end

  @guardrail_id System.get_env("REQ_LLM_BEDROCK_GUARDRAIL_ID", "4b2mqe48i9h9")

  for {route, model} <- @routes do
    @model model

    test "#{route}: applies a guardrail on bedrock-runtime" do
      opts =
        fixture_opts(
          "runtime_compatible_guardrail",
          Keyword.update!(
            @opts,
            :provider_options,
            &(&1 ++ [guardrail_identifier: @guardrail_id, guardrail_version: "DRAFT"])
          )
        )

      {:ok, response} =
        ReqLLM.generate_text(@model, "What is the weather like in Paris today?", opts)

      assert ReqLLM.Response.text(response) == "Guardrail blocked the input."
    end
  end
end

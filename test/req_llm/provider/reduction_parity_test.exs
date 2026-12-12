defmodule ReqLLM.Provider.ReductionParityTest do
  @moduledoc """
  Pins today's buffered-versus-streamed differences for each protocol family
  with `ReqLLM.Test.ReductionParity`. Each entry is one item of work for the
  V2-09 step of that family: the step removes the entry it makes equal, or
  keeps it as a recorded difference. Every view field that is not listed is
  equal in both paths.

  The second test of each family proves that the `ReqLLM.Provider.Reduction`
  value carries what the streamed path needs: reduced from the same chunks and
  metadata, it projects through today's builder to the same response view.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures

  @moduletag :capture_log

  @streamed_usage_keys [
    :add_reasoning_to_cost,
    :billing_usage_complete,
    :cache_creation,
    :cache_creation_tokens,
    :cache_read_tokens,
    :cache_write_tokens,
    :cache_write_tokens_by_ttl,
    :cached_input,
    :cached_tokens,
    :image_usage,
    :input,
    :input_includes_cached,
    :input_tokens,
    :output,
    :output_tokens,
    :pricing,
    :reasoning,
    :reasoning_tokens,
    :tool_usage,
    :tool_use_input_tokens,
    :total_tokens,
    :usage_reported
  ]

  @buffered_usage_keys [
    :cache_creation_tokens,
    :cached_tokens,
    :image_usage,
    :input_tokens,
    :output_tokens,
    :pricing,
    :reasoning_tokens,
    :tool_usage,
    :tool_use_input_tokens,
    :total_tokens
  ]

  @hello_then_think [text: "Hello", thinking: "Think"]
  @think_then_hello [thinking: "Think", text: "Hello"]

  for family <- Fixtures.families() do
    @family family

    describe "#{family}" do
      test "buffered and streamed responses differ only in the pinned fields" do
        for scenario <- Fixtures.scenarios() do
          result = ReductionParity.run(@family, scenario)

          assert result.differences == pinned(@family, scenario),
                 "#{@family} #{scenario}: #{inspect(result.differences, pretty: true)}"
        end
      end

      test "the reduction value projects to the streamed response" do
        for scenario <- Fixtures.scenarios() do
          events = Fixtures.stream_events(@family, scenario)
          opts = Fixtures.scenario_options(scenario)

          {reduction, {:ok, reduced}} = ReductionParity.reduce_stream(@family, events, opts)
          %{streamed_view: streamed_view} = ReductionParity.run(@family, scenario)

          assert ReductionParity.view(reduced) == streamed_view
          assert reduction.terminal == :complete
          assert reduction.chunk_count == length(Reduction.chunks(reduction))
          assert reduction.usage == reduction.metadata.usage
          assert reduction.usage_source == :stream
          assert reduction.usage_reports != []
        end
      end
    end
  end

  defp pinned(family, scenario) do
    %{usage_keys: {@streamed_usage_keys, buffered_usage_keys(family)}}
    |> Map.merge(family_differences(family, scenario))
    |> Map.merge(scenario_differences(family, scenario))
  end

  defp buffered_usage_keys(:openai_responses),
    do: Enum.sort([:usage_reported | @buffered_usage_keys])

  defp buffered_usage_keys(:anthropic) do
    Enum.sort(
      [:cache_creation_input_tokens, :cache_read_input_tokens, :usage_reported] ++
        @buffered_usage_keys
    )
  end

  defp buffered_usage_keys(:bedrock_converse) do
    Enum.sort(
      [:cache_read_tokens, :cache_write_tokens, :input_includes_cached] ++ @buffered_usage_keys
    )
  end

  defp buffered_usage_keys(_family), do: @buffered_usage_keys

  defp family_differences(:openai_chat, _scenario) do
    %{
      provider_meta: {%{}, %{"api_type" => "chat_completions", "object" => "chat.completion"}},
      message_metadata: {%{response_id: "chatcmpl_1"}, %{}}
    }
  end

  defp family_differences(:openai_responses, _scenario) do
    %{
      provider_meta:
        {%{"object" => "response", "status" => "completed"},
         %{"api_type" => "responses", "object" => "response", "status" => "completed"}}
    }
  end

  defp family_differences(:anthropic, scenario) do
    stop_reason = if scenario == :tool_call, do: "tool_use", else: "end_turn"

    %{
      provider_meta:
        {%{"stop_reason" => stop_reason},
         %{
           "role" => "assistant",
           "stop_reason" => stop_reason,
           "stop_sequence" => nil,
           "type" => "message"
         }},
      message_metadata: {%{response_id: "msg_1"}, %{}}
    }
  end

  defp family_differences(:google, _scenario),
    do: %{id: {{:generated, "resp_"}, {:generated, "google-"}}}

  defp family_differences(:bedrock_converse, _scenario),
    do: %{id: {{:generated, "resp_"}, "unknown"}}

  defp scenario_differences(:openai_chat, :reasoning) do
    usage = %{
      input_tokens: 4,
      output_tokens: 2,
      total_tokens: 6,
      reasoning_tokens: 0,
      cached_tokens: 0,
      cache_creation_tokens: 0
    }

    detail = %{
      format: "openai-reasoning-content-v1",
      signature: nil,
      provider: :openai,
      encrypted?: false,
      provider_data: nil
    }

    %{
      usage: {usage, %{usage | reasoning_tokens: 2}},
      reasoning_details:
        {[
           Map.merge(detail, %{index: 0, text: "Thi"}),
           Map.merge(detail, %{index: 1, text: "nk"})
         ], nil}
    }
  end

  defp scenario_differences(:anthropic, :reasoning) do
    detail = %{
      index: 0,
      format: "anthropic-thinking-v1",
      signature: "sig_1",
      text: "Think",
      provider: :anthropic,
      encrypted?: true,
      provider_data: %{"type" => "thinking"}
    }

    blocks = [
      %{"signature" => "sig_1", "thinking" => "Think", "type" => "thinking"},
      %{"text" => "Hello", "type" => "text"}
    ]

    snapshot = fn content -> %{content: content, tool_calls: nil, reasoning_details: [detail]} end

    %{
      content: {@hello_then_think, @think_then_hello},
      message_metadata:
        {%{
           response_id: "msg_1",
           anthropic_content_snapshot: snapshot.(@hello_then_think),
           anthropic_content_blocks: blocks
         },
         %{
           anthropic_content_snapshot: snapshot.(@think_then_hello),
           anthropic_content_blocks: blocks
         }},
      context_last: {@hello_then_think, @think_then_hello}
    }
  end

  defp scenario_differences(:anthropic, :tool_call), do: %{content: {[text: ""], []}}

  defp scenario_differences(:google, :tool_call) do
    %{
      tool_calls:
        {[{{:generated, "call_"}, "function", "lookup", %{"q" => "elixir"}}],
         [{{:generated, "tool_call_"}, "function", "lookup", %{"q" => "elixir"}}]}
    }
  end

  defp scenario_differences(family, :reasoning)
       when family in [:openai_responses, :google, :bedrock_converse] do
    %{
      content: {@hello_then_think, @think_then_hello},
      context_last: {@hello_then_think, @think_then_hello}
    }
  end

  defp scenario_differences(_family, _scenario), do: %{}
end

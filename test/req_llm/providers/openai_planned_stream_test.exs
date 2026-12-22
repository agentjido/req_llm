defmodule ReqLLM.Providers.OpenAIPlannedStreamTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.ProviderTest.Comprehensive
  alias ReqLLM.RequestPlan
  alias ReqLLM.Streaming.FinchClient
  alias ReqLLM.Test.CallTrace

  test "stream_text hands its Finch chat plan to OpenAI inside the stream server" do
    {_response, calls} =
      CallTrace.calls(
        [
          {FinchClient, :start_planned_stream, 5},
          {FinchClient, :start_stream, 5},
          {FinchClient, :start_stream, 6},
          {OpenAI, :attach_planned_stream, 4},
          {OpenAI, :attach_stream, 4}
        ],
        fn -> Comprehensive.streaming(:openai, "openai:chat-latest") end,
        spawned: true
      )

    assert [[%RequestPlan{transport: :finch, operation: :chat, provider_module: OpenAI} | _]] =
             CallTrace.calls_to(calls, FinchClient, :start_planned_stream)

    assert [[%RequestPlan{operation: :chat, provider_module: OpenAI} | _]] =
             CallTrace.calls_to(calls, OpenAI, :attach_planned_stream)

    assert CallTrace.calls_to(calls, FinchClient, :start_stream) == []
    assert CallTrace.calls_to(calls, OpenAI, :attach_stream) == []
  end

  test "OpenAI chat plans reach attach_planned_stream/4 instead of attach_stream/4" do
    {:ok, context} = ReqLLM.Context.normalize("Hello")
    model = ReqLLM.model!("openai:gpt-4o-mini")
    opts = [api_key: "adapter-test-key"]

    assert {:ok, plan} = RequestPlan.from_stream(model, :chat, OpenAI, opts)

    {result, calls} =
      CallTrace.calls(
        [{OpenAI, :attach_planned_stream, 4}, {OpenAI, :attach_stream, 4}],
        fn -> Adapter.attach_planned_stream(plan, context, opts, ReqLLM.Finch) end
      )

    assert {:ok, %Finch.Request{}} = result

    assert [[^plan, ^context, ^opts, ReqLLM.Finch]] =
             CallTrace.calls_to(calls, OpenAI, :attach_planned_stream)

    assert CallTrace.calls_to(calls, OpenAI, :attach_stream) == []
  end
end

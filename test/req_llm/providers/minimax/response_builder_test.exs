defmodule ReqLLM.Providers.Minimax.ResponseBuilderTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.StreamChunk

  defp model do
    %LLMDB.Model{
      id: "MiniMax-M2.7",
      model: "MiniMax-M2.7",
      provider_model_id: "MiniMax-M2.7",
      provider: :minimax,
      capabilities: %{chat: true},
      limits: %{context: 204_800, output: 2048},
      extra: %{wire: %{protocol: "openai_chat"}}
    }
  end

  defp detail(attrs) do
    struct!(
      %ReasoningDetails{
        provider: :minimax,
        format: "MiniMax-response-v1",
        index: 0,
        encrypted?: false,
        provider_data: %{"type" => "reasoning.text"}
      },
      attrs
    )
  end

  defp build(chunks) do
    builder = ResponseBuilder.for_model(model())

    {:ok, response} =
      builder.build_response(chunks, %{finish_reason: :stop},
        context: Context.new([Context.user("Think.")]),
        model: model()
      )

    response
  end

  defp meta(details), do: StreamChunk.meta(%{reasoning_details: details})

  test "leaves responses without reasoning details untouched" do
    response = build([StreamChunk.text("Plain answer")])

    assert response.message.reasoning_details == nil
    assert ReqLLM.Response.text(response) == "Plain answer"
  end

  test "merges unsigned fragments by index and format and keeps other indexes apart" do
    response =
      build([
        meta([detail(text: "Step one, ")]),
        meta([detail(index: 1, text: "Other block")]),
        meta([detail(text: "step two.")]),
        meta([detail(text: nil)]),
        StreamChunk.text("Done")
      ])

    assert [
             %ReasoningDetails{index: 0, text: "Step one, step two."},
             %ReasoningDetails{index: 1, text: "Other block"}
           ] =
             response.message.reasoning_details

    assert List.last(response.context.messages).reasoning_details ==
             response.message.reasoning_details
  end

  test "keeps the first non-nil text when a fragment starts empty" do
    response =
      build([
        meta([detail(signature: "sig-1", text: nil)]),
        meta([detail(signature: "sig-1", text: "Late text", encrypted?: true)])
      ])

    assert [%ReasoningDetails{signature: "sig-1", text: "Late text", encrypted?: true}] =
             response.message.reasoning_details
  end

  test "passes details from other providers through without merging" do
    foreign = detail(provider: :openrouter, text: "foreign")

    response =
      build([
        meta([foreign]),
        meta([foreign]),
        meta([detail(signature: "sig-2", text: "own")])
      ])

    assert [^foreign, ^foreign, %ReasoningDetails{provider: :minimax, text: "own"}] =
             response.message.reasoning_details
  end
end

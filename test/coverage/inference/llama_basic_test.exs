defmodule ReqLLM.Coverage.Inference.LlamaBasicTest do
  use ExUnit.Case, async: false

  alias ReqLLM.{Context, Response}
  alias ReqLLM.ProviderTest.Inference
  alias ReqLLM.Test.CompatibilityScenario

  @moduletag :coverage
  @moduletag provider: :inference
  @moduletag model: "llama-3.2-1b-instruct"
  @moduletag timeout: 300_000

  @tag CompatibilityScenario.tag!(:basic)
  test "generates basic text" do
    text = Inference.generate_text(model(), "Say hello in one short sentence.", options("basic"))
    assert is_binary(text)
    assert text != ""
  end

  @tag CompatibilityScenario.tag!(:streaming)
  test "streams basic text" do
    text =
      Inference.stream_text(model(), "Say hello in one short sentence.", options("streaming"))

    assert is_binary(text)
    assert text != ""
  end

  @tag CompatibilityScenario.tag!(:usage)
  test "returns token usage" do
    Inference.assert_usage(model(), options("usage"))
  end

  @tag CompatibilityScenario.tag!(:token_limit)
  test "honors a small token limit" do
    Inference.assert_token_limit(model(), options("token_limit", max_tokens: 16))
  end

  @tag CompatibilityScenario.tag!(:context_append)
  test "continues a conversation" do
    assert {:ok, response} =
             ReqLLM.generate_text(
               model(),
               "Remember the code word ORANGE. Reply with remembered.",
               options("context_append_1")
             )

    context = Context.append(response.context, Context.user("What was the code word?"))

    assert {:ok, answer} =
             ReqLLM.generate_text(
               model(),
               context,
               options("context_append_2")
             )

    assert Response.text(answer) =~ ~r/orange/i
  end

  defp model do
    ReqLLM.model!(%{
      provider: :inference,
      id: "llama-3.2-1b-instruct",
      capabilities: %{
        chat: true,
        reasoning: %{enabled: false},
        tools: %{enabled: false, streaming: false, strict: false},
        json: %{native: true, schema: true, strict: true},
        streaming: %{text: true, tool_calls: false}
      },
      modalities: %{input: [:text], output: [:text]},
      limits: %{context: 60_000, output: 60_000}
    })
  end

  defp options(fixture, extra \\ []) do
    Inference.options(fixture, "reqllm-llama-", [max_tokens: 128, temperature: 0.0], extra)
  end
end

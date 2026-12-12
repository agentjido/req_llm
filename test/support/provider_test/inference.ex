defmodule ReqLLM.ProviderTest.Inference do
  @moduledoc "Shared checks for the three Inference model suites."

  import ExUnit.Assertions

  alias ReqLLM.{Response, StreamResponse}
  alias ReqLLM.Test.Helpers

  def options(fixture, task_prefix, defaults, extra) do
    base =
      defaults ++
        [
          max_retries: 0,
          provider_options: [
            inference_environment: "fixture",
            inference_task_id: task_prefix <> fixture
          ]
        ]

    Helpers.fixture_opts(fixture, Keyword.merge(base, extra))
  end

  def generate_text(model, prompt, options) do
    assert {:ok, response} = ReqLLM.generate_text(model, prompt, options)
    assert_tokens(response.usage)
    Response.text(response)
  end

  def stream_text(model, prompt, options) do
    assert {:ok, stream} = ReqLLM.stream_text(model, prompt, options)
    assert {:ok, response} = StreamResponse.to_response(stream)
    assert response.finish_reason == :stop
    assert_tokens(response.usage)
    Response.text(response)
  end

  def assert_usage(model, options) do
    assert {:ok, response} = ReqLLM.generate_text(model, "Reply with one word.", options)
    usage = response.usage
    assert_tokens(usage)
    assert usage.total_tokens == usage.input_tokens + usage.output_tokens
  end

  def assert_token_limit(model, options) do
    assert {:ok, response} =
             ReqLLM.generate_text(model, "Write a long list of numbers.", options)

    assert response.usage.output_tokens <= 16
  end

  defp assert_tokens(usage) do
    assert usage.input_tokens > 0
    assert usage.output_tokens > 0
  end
end

defmodule ReqLLM.Coverage.Azure.StreamingStructuredOutputTest do
  @moduledoc """
  Azure streams objects through the structured_output tool. The OpenAI adapter
  enables strict parameters only for :tool_strict. Claude always uses tools.

  The default and fallback modes reuse archived Azure streams. Strict mode
  and truncation use explicit test responses to check the request and parser.
  """

  use ExUnit.Case, async: false

  import ReqLLM.ProviderTest.ComprehensiveAssertions, only: [assert_profile: 1, assert_tool: 2]
  import ReqLLM.Test.Helpers

  alias ReqLLM.Test.{CompatibilityScenario, Env}

  @moduletag :coverage
  if Env.fixtures_mode() == :record, do: @moduletag(:integration)
  @moduletag provider: "azure"
  @moduletag timeout: 180_000

  @schema [
    name: [type: :string, required: true, doc: "Person's full name"],
    age: [type: :pos_integer, required: true, doc: "Person's age in years"],
    occupation: [type: :string, doc: "Person's job or profession"]
  ]

  @openai_model %{provider: :azure, id: "gpt-4o"}
  @claude_model "azure:claude-haiku-4-5"
  @prompt "Generate a software engineer profile"

  @tag CompatibilityScenario.tag!(:object_streaming_auto)
  @tag :fixture_reuse
  test "OpenAI uses the non-strict tool by default" do
    assert_openai_profile(:object_streaming, [])
  end

  @tag CompatibilityScenario.tag!(:object_streaming_json_schema)
  @tag :fixture_reuse
  test "OpenAI keeps the non-strict tool for json_schema" do
    assert_openai_profile(:object_streaming, openai_structured_output_mode: :json_schema)
  end

  @tag CompatibilityScenario.tag!(:object_streaming_tool_strict)
  test "OpenAI streams a strict tool call with parallel calls disabled" do
    assert_openai_profile(:object_streaming_tool_strict,
      openai_structured_output_mode: :tool_strict
    )
  end

  @tag CompatibilityScenario.tag!(:object_streaming_claude_tool)
  @tag model_family: "anthropic"
  @tag :fixture_reuse
  test "Claude streams the structured output tool" do
    assert_claude_profile([])
  end

  @tag CompatibilityScenario.tag!(:object_streaming_claude_auto)
  @tag model_family: "anthropic"
  @tag :fixture_reuse
  test "Claude keeps the structured output tool in auto mode" do
    assert_claude_profile(openai_structured_output_mode: :auto)
  end

  @tag CompatibilityScenario.tag!(:streaming_error_handling)
  test "an incomplete tool call reports the output limit" do
    opts = openai_options(:streaming_error_handling, 10, [])
    prompt = "Generate a very detailed software engineer profile with extensive background"
    response = stream_response(@openai_model, prompt, opts)
    assert truncated?(response)
    tokens = ReqLLM.Response.reasoning_tokens(response)
    assert is_integer(tokens) and tokens >= 0
    assert [call] = ReqLLM.Response.tool_calls(response)
    assert ReqLLM.ToolCall.name(call) == "structured_output"
    assert ReqLLM.ToolCall.to_map(call).metadata.error == {:args_lost, :json_decode_error}
  end

  defp assert_openai_profile(scenario, provider_options) do
    opts = openai_options(scenario, 500, provider_options)
    assert_streamed_profile(@openai_model, opts)
  end

  defp openai_options(scenario, limit, provider_options) do
    opts =
      param_bundles().deterministic
      |> Keyword.put(:max_tokens, limit)
      |> Keyword.put(:provider_options, provider_options)
      |> Keyword.merge(replay_options(@openai_model))

    fixture_opts(CompatibilityScenario.fixture!(scenario), opts)
  end

  defp assert_claude_profile(provider_options) do
    opts =
      fixture_opts(
        CompatibilityScenario.fixture!(:object_streaming),
        replay_options(@claude_model) ++
          [temperature: 1.0, max_tokens: 1225, provider_options: provider_options]
      )

    assert_streamed_profile(@claude_model, opts)
  end

  defp replay_options(model) do
    case {Env.fixtures_mode(), model} do
      {:record, _} ->
        []

      {:replay, @openai_model} ->
        [base_url: "https://fixture.openai.azure.com/openai", deployment: "gpt-4o"]

      {:replay, @claude_model} ->
        [base_url: "https://fixture.services.ai.azure.com"]
    end
  end

  defp assert_streamed_profile(model, opts) do
    response = stream_response(model, @prompt, opts)
    assert_profile(response)
    assert assert_tool(response, "structured_output") == ReqLLM.Response.object(response)
  end

  defp stream_response(model, prompt, opts) do
    assert {:ok, %ReqLLM.StreamResponse{} = stream} =
             ReqLLM.stream_object(model, prompt, @schema, opts)

    assert stream.stream
    assert stream.metadata_handle
    assert {:ok, %ReqLLM.Response{} = response} = ReqLLM.StreamResponse.to_response(stream)
    response
  end
end

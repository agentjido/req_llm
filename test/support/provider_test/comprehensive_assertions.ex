defmodule ReqLLM.ProviderTest.ComprehensiveAssertions do
  @moduledoc "Response checks shared by the model compatibility scenarios."

  import ExUnit.Assertions
  import ReqLLM.Test.Helpers, only: [assert_complete_text: 1]

  alias ReqLLM.{Message, Response, ToolCall}

  def assert_profile(response) do
    assert response.finish_reason in [:stop, :tool_calls]
    profile = Response.object(response)
    assert %{"name" => name, "age" => age} = profile
    assert is_binary(name) and String.trim(name) != ""
    assert is_integer(age) and age > 0
    if Map.has_key?(profile, "occupation"), do: assert(is_binary(profile["occupation"]))
  end

  def assert_tool(response, expected) do
    assert response.finish_reason in [:stop, :tool_calls]
    assert [%ToolCall{id: id} = call] = Response.tool_calls(response)
    assert is_binary(id) and String.trim(id) != ""
    assert ToolCall.name(call) == expected
    assert {:ok, args} = Jason.decode(ToolCall.args_json(call))
    assert is_map(args)
    args
  end

  def assert_sum(response) do
    assert_complete_text(response)
    assert String.trim(Response.text(response)) =~ ~r/\Asum\s*=\s*5\z/i
  end

  def assert_limited(response, limit, expected \\ :length) do
    assert Response.tool_calls(response) == []
    assert response.finish_reason == expected
    assert %{output_tokens: output} = response.usage
    assert is_integer(limit) and limit > 0
    assert is_integer(output) and output > 0
    assert output <= limit
    text = ReqLLM.Test.Helpers.combined_content(response) |> String.trim()

    case expected do
      :length -> assert text != "" or Response.reasoning_tokens(response) > 0
      :stop -> assert output < limit and String.length(text) >= 150
    end
  end

  def assert_reasoning(response, answer) do
    assert_complete_text(response)
    assert Response.text(response) =~ answer

    for detail <- response.message.reasoning_details || [] do
      assert %Message.ReasoningDetails{} = detail
      assert is_atom(detail.provider) and not is_nil(detail.provider)
      assert is_binary(detail.format) and detail.format != ""
      assert is_integer(detail.index) and detail.index >= 0
      assert is_boolean(detail.encrypted?)
    end
  end

  def assert_usage_response(response) do
    assert response.finish_reason in [:stop, :length]
    assert Response.tool_calls(response) == []
    assert %{cached_tokens: _, reasoning_tokens: _, pricing: _} = response.usage

    assert String.trim(Response.text(response) || "") != "" or
             Response.reasoning_tokens(response) > 0
  end

  def assert_usage(usage) do
    assert is_map(usage)

    for key <- [:input_tokens, :output_tokens, :total_tokens] do
      assert is_integer(usage[key]) and usage[key] >= 0, "Invalid usage field #{key}"
    end

    assert usage.input_tokens > 0
    assert usage.total_tokens >= max(usage.input_tokens, usage.output_tokens)

    for key <- [:cached_tokens, :cached_input, :reasoning_tokens, :reasoning],
        Map.has_key?(usage, key) do
      assert is_integer(usage[key]) and usage[key] >= 0, "Invalid usage field #{key}"
    end

    if Map.has_key?(usage, :pricing), do: assert_pricing(usage)
  end

  defp assert_pricing(%{pricing: %{status: :priced, currency: "USD", total: total}} = usage) do
    assert is_number(total) and total >= 0
    assert usage[:total_cost] == total

    if usage[:provider_cost] do
      assert usage.provider_cost[:cost] == total
    end

    if is_nil(usage[:provider_cost]) or Map.has_key?(usage, :input_cost) or
         Map.has_key?(usage, :output_cost) do
      assert is_number(usage[:input_cost]) and usage.input_cost >= 0
      assert is_number(usage[:output_cost]) and usage.output_cost >= 0
    end
  end

  defp assert_pricing(%{pricing: %{status: status}} = usage) when status in [:priced, :unknown] do
    for key <- [:input_cost, :output_cost, :total_cost], do: refute(Map.has_key?(usage, key))
  end

  defp assert_pricing(_usage),
    do: flunk("Expected pricing information or explicit unknown pricing")
end

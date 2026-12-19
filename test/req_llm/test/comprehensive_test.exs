defmodule ReqLLM.Test.ComprehensiveTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Response, ToolCall}
  alias ReqLLM.ProviderTest.Comprehensive
  alias ReqLLM.ProviderTest.ComprehensiveAssertions, as: Checks
  alias ReqLLM.Test.Helpers

  defp reply(message, reason) do
    %Response{
      id: "test",
      model: "example",
      message: message,
      context: Context.new([Context.user("Hello"), message]),
      finish_reason: reason
    }
  end

  test "basic text requires a complete assistant answer with no tool calls" do
    text = Context.assistant("OK")
    tool = Context.assistant("OK", tool_calls: [ToolCall.new("id", "get_weather", "{}")])
    good = reply(text, :stop)
    assert ^good = Helpers.assert_basic_response({:ok, good})

    for bad <- [
          reply(text, :length),
          reply(text, :error),
          reply(text, :incomplete),
          reply(tool, :stop),
          reply(Context.assistant("  "), :stop)
        ] do
      assert_raise ExUnit.AssertionError, fn -> Helpers.assert_basic_response({:ok, bad}) end
    end
  end

  test "a complete profile must match the requested schema, even with reasoning tokens" do
    profile = %{"name" => "Dana", "age" => 31}

    response = %{
      reply(Context.assistant(""), :stop)
      | object: profile,
        usage: %{reasoning_tokens: 9}
    }

    Checks.assert_profile(response)

    for value <- [
          nil,
          %{},
          %{"name" => "Dana"},
          %{profile | "name" => " "},
          %{profile | "age" => 0}
        ] do
      assert_raise ExUnit.AssertionError, fn ->
        Checks.assert_profile(%{response | object: value})
      end
    end

    assert_raise ExUnit.AssertionError, fn ->
      Checks.assert_profile(%{response | finish_reason: :length})
    end
  end

  test "only force an Anthropic tool when the model can disable thinking" do
    assert Comprehensive.supports_forced_tool_choice?("anthropic:claude-haiku-4-5-20251001")
    refute Comprehensive.supports_forced_tool_choice?("anthropic:claude-sonnet-5-5")
    refute Comprehensive.supports_forced_tool_choice?("anthropic:claude-opus-5-5")
  end

  test "tool selection needs the requested tool and valid JSON arguments" do
    call = ToolCall.new("id", "get_weather", ~s({"location":"Paris"}))
    response = fn calls -> reply(Context.assistant("", tool_calls: calls), :tool_calls) end
    assert %{"location" => "Paris"} = Checks.assert_tool(response.([call]), "get_weather")

    for calls <- [
          [],
          [call, call],
          [ToolCall.new("id", "tell_joke", "{}")],
          [ToolCall.new("id", "get_weather", "{")]
        ] do
      assert_raise ExUnit.AssertionError, fn ->
        Checks.assert_tool(response.(calls), "get_weather")
      end
    end
  end

  test "the second tool turn must return the requested sum" do
    Checks.assert_sum(reply(Context.assistant("sum=5"), :stop))

    for text <- ["sum=50", "sum=5.5", "5 was wrong. sum=6"] do
      assert_raise ExUnit.AssertionError, fn ->
        Checks.assert_sum(reply(Context.assistant(text), :stop))
      end
    end
  end

  test "a token limit must truncate text or reasoning within the requested budget" do
    text = Context.assistant(String.duplicate("dragon ", 30))
    reply = %{reply(text, :length) | usage: %{output_tokens: 50}}
    empty = %{reply | message: Context.assistant(" ")}
    tool = Context.assistant("Once", tool_calls: [ToolCall.new("id", "get_weather", "{}")])
    Checks.assert_limited(reply, 50)
    Checks.assert_limited(%{empty | usage: %{output_tokens: 49, reasoning_tokens: 49}}, 50)

    for invalid_limit <- [nil, 0, -1, 50.0] do
      assert_raise ExUnit.AssertionError, fn -> Checks.assert_limited(reply, invalid_limit) end
    end

    for bad <- [
          empty,
          %{reply | message: tool},
          %{reply | finish_reason: :stop},
          %{reply | finish_reason: :error},
          %{reply | usage: nil},
          %{reply | usage: %{output_tokens: 0}},
          %{reply | usage: %{output_tokens: 51}}
        ] do
      assert_raise ExUnit.AssertionError, fn -> Checks.assert_limited(bad, 50) end
    end
  end

  test "only legacy fixtures may finish a long reply before the limit" do
    text = Context.assistant(String.duplicate("dragon ", 30))
    response = %{reply(text, :stop) | usage: %{output_tokens: 70}}
    assert_raise ExUnit.AssertionError, fn -> Checks.assert_limited(response, 3000) end
    Checks.assert_limited(response, 3000, :stop)

    assert_raise ExUnit.AssertionError, fn ->
      Checks.assert_limited(%{response | finish_reason: :length}, 3000, :stop)
    end

    assert_raise ExUnit.AssertionError, fn -> Checks.assert_limited(response, 70, :stop) end
  end

  test "usage requires text or recorded reasoning, even with a successful stop" do
    empty = reply(Context.assistant(" \n"), :stop)
    usage = %{cached_tokens: 0, reasoning_tokens: 0, pricing: %{status: :unknown}}

    assert_raise ExUnit.AssertionError, fn ->
      Checks.assert_usage_response(%{empty | usage: usage})
    end

    Checks.assert_usage_response(%{empty | usage: %{usage | reasoning_tokens: 2}})
  end

  test "provider totals need no invented split and must match the reported charge" do
    usage = %{
      input_tokens: 2,
      output_tokens: 3,
      total_tokens: 5,
      provider_cost: %{cost: 0.01},
      pricing: %{status: :priced, currency: "USD", total: 0.01},
      total_cost: 0.01
    }

    Checks.assert_usage(usage)
    catalog = Map.delete(usage, :provider_cost)
    Checks.assert_usage(Map.merge(catalog, %{input_cost: 0.004, output_cost: 0.006}))

    for bad <- [
          catalog,
          Map.put(usage, :input_cost, 0.001),
          %{usage | total_cost: 0.02},
          %{usage | provider_cost: %{cost: 0.02}},
          %{usage | total_tokens: 1},
          %{usage | input_tokens: -1}
        ] do
      assert_raise ExUnit.AssertionError, fn -> Checks.assert_usage(bad) end
    end
  end
end

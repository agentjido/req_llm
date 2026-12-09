defmodule ReqLLM.Provider.Defaults.OpenAIUsage do
  @moduledoc false

  def parse_openai_usage(usage, choices \\ [])

  def parse_openai_usage(usage, choices) when is_map(usage) do
    input = openai_usage_counter(usage, "prompt_tokens")
    output = openai_usage_counter(usage, "completion_tokens")
    total = openai_usage_counter(usage, "total_tokens", openai_total_tokens(input, output))
    tool_use_input_tokens = openai_usage_counter(usage, "tool_use_input_tokens", nil)

    reasoning_from_details =
      openai_usage_detail(usage, "completion_tokens_details", "reasoning_tokens")

    reasoning_tokens =
      case ReqLLM.Usage.Normalize.normalize_counter(reasoning_from_details) do
        value when value in [nil, 0] -> infer_reasoning_from_choices(choices, output)
        value -> value
      end

    cached_tokens =
      case openai_usage_detail(usage, "prompt_tokens_details", "cached_tokens") do
        nil -> openai_usage_counter(usage, "prompt_cache_hit_tokens")
        count -> count
      end

    cache_creation_tokens =
      openai_usage_detail(usage, "prompt_tokens_details", "cache_write_tokens")

    base = %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: total,
      cached_tokens: cached_tokens,
      reasoning_tokens: reasoning_tokens
    }

    base =
      base
      |> maybe_put_tool_use_input_tokens(tool_use_input_tokens)
      |> maybe_put_cache_creation_tokens(cache_creation_tokens)
      |> maybe_put_openai_usage_reported(usage)
      |> maybe_mark_invalid_openai_details(usage)

    extra =
      Map.drop(
        usage,
        [
          "prompt_tokens",
          "completion_tokens",
          "total_tokens",
          "tool_use_input_tokens",
          "prompt_tokens_details",
          "completion_tokens_details"
        ] ++ openai_internal_usage_keys()
      )

    Map.merge(base, extra)
  end

  def parse_openai_usage(_, _choices),
    do: %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      usage_reported: %{input: false, output: false}
    }

  defp openai_usage_counter(usage, key, default \\ 0) do
    usage
    |> Map.get(key)
    |> openai_usage_default(default)
    |> ReqLLM.Usage.Normalize.normalize_counter()
  end

  defp openai_usage_default(nil, default), do: default
  defp openai_usage_default(value, _default), do: value

  defp openai_usage_detail(usage, key, field) do
    case Map.get(usage, key) do
      details when is_map(details) -> Map.get(details, field)
      _ -> nil
    end
  end

  defp openai_total_tokens(input, output) when is_number(input) and is_number(output),
    do: input + output

  defp openai_total_tokens(_input, _output), do: nil

  defp maybe_mark_invalid_openai_details(base, usage) do
    valid? =
      Enum.all?(["prompt_tokens_details", "completion_tokens_details"], fn key ->
        value = Map.get(usage, key)
        is_nil(value) or is_map(value)
      end)

    if valid?, do: base, else: Map.put(base, :billing_usage_complete, false)
  end

  defp maybe_put_openai_usage_reported(base, usage) do
    reported = %{
      input: not is_nil(Map.get(usage, "prompt_tokens")),
      output: not is_nil(Map.get(usage, "completion_tokens"))
    }

    if reported.input and reported.output,
      do: base,
      else: Map.put(base, :usage_reported, reported)
  end

  defp openai_internal_usage_keys do
    keys = [
      :input,
      :output,
      :reasoning,
      :cached_input,
      :cache_creation,
      :input_tokens,
      :output_tokens,
      :total_tokens,
      :cache_read_tokens,
      :cache_write_tokens,
      :cached_tokens,
      :cache_creation_tokens,
      :reasoning_tokens,
      :tool_use_input_tokens,
      :cache_write_tokens_by_ttl,
      :usage_reported,
      :billing_usage_complete,
      :input_includes_cached,
      :add_reasoning_to_cost
    ]

    keys ++ Enum.map(keys, &Atom.to_string/1)
  end

  defp maybe_put_cache_creation_tokens(usage, nil), do: usage

  defp maybe_put_cache_creation_tokens(usage, tokens),
    do: Map.put(usage, :cache_creation_tokens, tokens)

  defp maybe_put_tool_use_input_tokens(usage, nil), do: usage

  defp maybe_put_tool_use_input_tokens(usage, tokens),
    do: Map.put(usage, :tool_use_input_tokens, tokens)

  # DeepSeek R1 models return reasoning in "reasoning_content" field
  # When present, we use completion_tokens as reasoning_tokens
  defp infer_reasoning_from_choices(choices, completion_tokens) when is_list(choices) do
    has_reasoning_content =
      Enum.any?(choices, fn choice ->
        case get_in(choice, ["message", "reasoning_content"]) do
          content when is_binary(content) and content != "" -> true
          _ -> false
        end
      end)

    if has_reasoning_content, do: completion_tokens, else: 0
  end

  defp infer_reasoning_from_choices(_, _), do: 0
end

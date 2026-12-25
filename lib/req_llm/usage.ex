defmodule ReqLLM.Usage do
  @moduledoc """
  Usage normalization helpers.

  Provides a stable entrypoint for normalizing provider usage maps to ReqLLM's
  canonical usage shape.
  """

  alias ReqLLM.MapAccess
  alias ReqLLM.Usage.Normalize

  @counter_keys [
    :input_tokens,
    :output_tokens,
    :total_tokens,
    :input,
    :output,
    :cache_read_tokens,
    :cache_write_tokens,
    :cached_tokens,
    :reasoning_tokens,
    :tool_use_input_tokens,
    :cache_creation_tokens,
    :reasoning,
    :cached_input,
    :cache_creation,
    :compute_units
  ]

  @counter_key_strings Enum.map(@counter_keys, &Atom.to_string/1)

  @zero_usage %{
    input_tokens: 0,
    output_tokens: 0,
    total_tokens: 0,
    input: 0,
    output: 0,
    cache_read_tokens: 0,
    cache_write_tokens: 0,
    cached_tokens: 0,
    reasoning_tokens: 0,
    tool_use_input_tokens: 0,
    cache_creation_tokens: 0
  }

  @doc """
  Normalize usage into a canonical map.

  Guarantees these canonical keys:
  - `:input_tokens`
  - `:output_tokens`
  - `:total_tokens`
  - `:tool_use_input_tokens`
  - `:input_includes_cached`

  Also guarantees compatibility aliases:
  - `:input`
  - `:output`
  - `:cached_tokens` for `:cache_read_tokens`
  - `:cache_creation_tokens` for `:cache_write_tokens`

  Prompt cache reads and writes are available as separate counters:
  - `:cache_read_tokens`
  - `:cache_write_tokens`

  When available, `:usage_reported` contains `:cache_read` and `:cache_write`.
  A value of `true` means the provider sent the count, including zero.
  A value of `false` means the provider sent usage without that count.
  If the key is absent, the reporting status is unknown.

  `:tool_use_input_tokens` reports input tokens that provider tools add to the
  model context. It remains separate from `:input_tokens` because billing rules
  can differ by provider and tool.

  `:input_tokens` keeps the provider's counting rules. Read
  `:input_includes_cached` to determine how the cache counters relate to it:

  - `true`: input includes cache reads and writes, as in OpenAI usage.
  - `false`: input excludes cache reads and writes, as in Anthropic usage.
    Add `:cache_read_tokens` and `:cache_write_tokens` to obtain the full
    prompt count.

  An explicit `:input_includes_cached` value is preserved. Otherwise, the
  flag is inferred from the usage format and defaults to `true` when the
  format is unknown. Non-map inputs return zero counters and this flag set
  to `true`.

  A valid explicit `:total_tokens` value is preserved. When no total is
  supplied, the total is `:input_tokens + :output_tokens +
  :tool_use_input_tokens`. This derived total excludes cache reads and writes
  when `:input_includes_cached` is `false`. It is therefore not always the
  full token count for the request.

  Canonical counters accept numbers and base-10 integer strings. Malformed
  component counters remain visible instead of becoming zero. A malformed
  explicit total is replaced only when valid input and output counters can
  produce a derived total.
  """
  @spec normalize(map() | any()) :: map()
  def normalize(usage) when is_map(usage) do
    normalized = Normalize.normalize(usage)

    input_tokens = Map.fetch!(normalized, :input_tokens)
    output_tokens = Map.fetch!(normalized, :output_tokens)

    total_tokens =
      case MapAccess.get(normalized, :total_tokens) do
        nil ->
          derive_total_tokens(
            input_tokens,
            output_tokens,
            Map.fetch!(normalized, :tool_use_input_tokens)
          )

        value ->
          value
      end

    normalized
    |> Map.put(:input_tokens, input_tokens)
    |> Map.put(:output_tokens, output_tokens)
    |> Map.put(:total_tokens, total_tokens)
    |> Map.put(:input, input_tokens)
    |> Map.put(:output, output_tokens)
  end

  def normalize(_) do
    Map.take(@zero_usage, [
      :input_tokens,
      :output_tokens,
      :total_tokens,
      :input,
      :output,
      :cache_read_tokens,
      :cache_write_tokens,
      :cached_tokens,
      :tool_use_input_tokens,
      :cache_creation_tokens
    ])
    |> Map.put(:input_includes_cached, true)
  end

  @doc """
  Zero out a usage map for application-layer cache hits.

  Existing keys are preserved where possible, but numeric values are reset so
  callers can reliably distinguish response-cache hits from provider-native
  cache reads that still incur an API call.
  """
  @spec zero(map() | any()) :: map()
  def zero(usage) when is_map(usage) do
    usage
    |> Map.drop([:provider_cost, "provider_cost"])
    |> zero_usage_map()
    |> then(&Map.merge(@zero_usage, &1))
  end

  def zero(_), do: @zero_usage

  @doc """
  Merge two usage maps and take the maximum numeric value for each field.

  Canonical token counters can be numbers or base-10 integer strings. Valid
  integer strings are normalized before cumulative values are compared.
  Malformed counters remain visible when no valid value exists, but they do
  not replace an earlier valid counter and are not used to recompute totals.
  Missing input or output counters keep the existing zero default. The total
  is the larger of the reported total and the sum of input, output, and
  tool-use input tokens.
  """
  @spec merge(map(), map()) :: map()
  def merge(existing, incoming) when is_map(existing) and is_map(incoming) do
    existing
    |> normalize_counter_values()
    |> Map.merge(normalize_counter_values(incoming), &merge_value/3)
    |> recompute_totals()
  end

  defp recompute_totals(usage) do
    input = Map.get(usage, :input_tokens, 0)
    output = Map.get(usage, :output_tokens, 0)
    tool_use_input = Map.get(usage, :tool_use_input_tokens, 0)

    usage =
      if is_number(input) and is_number(output) and is_number(tool_use_input) do
        derived_total = input + output + tool_use_input

        total =
          case Map.get(usage, :total_tokens) do
            reported when is_number(reported) -> max(reported, derived_total)
            _ -> derived_total
          end

        Map.put(usage, :total_tokens, total)
      else
        usage
      end

    usage
    |> Map.put(:input, input)
    |> Map.put(:output, output)
  end

  defp normalize_counter_values(usage) do
    Map.new(usage, fn
      {key, value} when key in @counter_keys ->
        {key, Normalize.normalize_counter(value)}

      {:cache_write_tokens_by_ttl, groups} when is_map(groups) ->
        {:cache_write_tokens_by_ttl,
         Map.new(groups, fn {ttl, count} -> {ttl, Normalize.normalize_counter(count)} end)}

      entry ->
        entry
    end)
  end

  defp merge_value(key, existing, incoming)
       when key in [:cache_write_tokens_by_ttl, :cache_creation] and is_map(existing) and
              is_map(incoming) do
    Map.merge(existing, incoming, fn
      _key, old, new when is_number(old) and is_number(new) -> max(old, new)
      _key, old, new when is_number(old) or is_nil(new) -> old
      _key, _old, new -> new
    end)
  end

  defp merge_value(key, existing, incoming) when key in @counter_keys do
    cond do
      is_number(existing) and is_number(incoming) -> max(existing, incoming)
      is_number(existing) -> existing
      is_number(incoming) -> incoming
      is_nil(incoming) -> existing
      true -> incoming
    end
  end

  defp merge_value(:usage_reported, existing, incoming) do
    Map.merge(existing, incoming, fn _key, old, new -> old or new end)
  end

  defp merge_value(:billing_usage_complete, existing, incoming) do
    existing and incoming
  end

  defp merge_value(:cache_write_tokens_by_ttl, existing, _incoming) when is_map(existing),
    do: existing

  defp merge_value(:provider_cost, existing, nil) when is_map(existing),
    do: existing

  defp merge_value(_key, existing, incoming) do
    if is_number(existing) and is_number(incoming), do: max(existing, incoming), else: incoming
  end

  defp derive_total_tokens(input_tokens, output_tokens, tool_use_input_tokens)
       when is_number(input_tokens) and is_number(output_tokens) and
              is_number(tool_use_input_tokens),
       do: input_tokens + output_tokens + tool_use_input_tokens

  defp derive_total_tokens(_, _, _), do: nil

  defp zero_usage_map(usage) do
    Map.new(usage, fn
      {key, _value} when key in @counter_keys -> {key, 0}
      {key, _value} when key in @counter_key_strings -> {key, 0}
      {key, value} -> {key, zero_usage_value(value)}
    end)
  end

  defp zero_usage_value(value) when is_number(value), do: 0
  defp zero_usage_value(value) when is_map(value), do: zero_usage_map(value)
  defp zero_usage_value(value) when is_list(value), do: Enum.map(value, &zero_usage_value/1)
  defp zero_usage_value(value), do: value
end

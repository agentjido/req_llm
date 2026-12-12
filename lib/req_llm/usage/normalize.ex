defmodule ReqLLM.Usage.Normalize do
  @moduledoc false

  alias ReqLLM.MapAccess
  alias ReqLLM.Usage.Image
  alias ReqLLM.Usage.ProviderCost
  alias ReqLLM.Usage.Tool

  @spec image_usage(any()) :: map()
  def image_usage(usage), do: Image.normalize(usage)

  @spec normalize(map()) :: map()
  def normalize(usage) when is_map(usage) do
    input_includes_cached = detect_input_includes_cached(usage)
    compute_units = normalize_counter(MapAccess.get_raw(usage, :compute_units))
    add_reasoning = MapAccess.get_raw(usage, :add_reasoning_to_cost)

    raw_input = MapAccess.first_present(usage, [:input, :prompt_tokens, :input_tokens])
    raw_output = MapAccess.first_present(usage, [:output, :completion_tokens, :output_tokens])
    input = normalize_token_counter(raw_input)
    output = normalize_token_counter(raw_output)

    reasoning =
      case MapAccess.first_present(usage, [:reasoning, :reasoning_tokens]) do
        nil -> get_reasoning_tokens(usage)
        value -> normalize_counter(value)
      end

    tool_use_input =
      usage
      |> MapAccess.first_present([:tool_use_input_tokens, :toolUsePromptTokenCount])
      |> normalize_token_counter()

    read = raw_cache_read(usage)
    write = raw_cache_write(usage)
    cached_input = cache_count(read, input, input_includes_cached)
    cache_creation = cache_count(cache_write_total(write), input, input_includes_cached)
    {cache_write_tokens_by_ttl, groups_valid?} = cache_write_groups(usage)
    total_tokens = total_tokens_from_usage(usage, input, output, tool_use_input)

    {reported, reported_valid?} = normalize_usage_reported(usage, raw_input, raw_output)

    canonical = %{
      billing_usage_complete:
        MapAccess.get_raw(usage, :billing_usage_complete) in [nil, true] and
          valid_token_count?(input) and valid_token_count?(output) and
          valid_token_count?(reasoning) and
          valid_token_count?(tool_use_input) and
          compute_units in [nil, 0] and
          reported_valid? and
          boolean_fact_valid?(MapAccess.get_raw(usage, :input_includes_cached)) and
          boolean_fact_valid?(add_reasoning) and
          groups_valid? and
          cache_counts_consistent?(read, write, input, input_includes_cached) and
          Tool.valid_usage?(MapAccess.get_raw(usage, :tool_usage)) and
          Image.valid_usage?(MapAccess.get_raw(usage, :image_usage)),
      usage_reported: reported,
      input: input,
      output: output,
      reasoning: reasoning,
      tool_use_input_tokens: tool_use_input,
      cached_input: cached_input,
      cache_creation: cache_creation,
      input_includes_cached: input_includes_cached,
      add_reasoning_to_cost:
        if(is_nil(add_reasoning), do: google_gemini_format?(usage), else: add_reasoning),
      tool_usage: resolve_tool_usage(usage),
      image_usage: image_usage(MapAccess.get(usage, :image_usage)),
      input_tokens: input,
      output_tokens: output,
      total_tokens: total_tokens,
      cache_read_tokens: cached_input,
      cache_write_tokens: cache_creation,
      cached_tokens: cached_input,
      cache_creation_tokens: cache_creation,
      cache_write_tokens_by_ttl: cache_write_tokens_by_ttl,
      reasoning_tokens: reasoning
    }

    retained =
      usage
      |> Map.take([
        :cache_storage_token_hours,
        "cache_storage_token_hours",
        :input_tokens_details,
        "input_tokens_details",
        :output_tokens_details,
        "output_tokens_details"
      ])
      |> Map.merge(canonical)

    retained =
      if is_nil(compute_units) do
        retained
      else
        Map.put(retained, :compute_units, compute_units)
      end

    case ProviderCost.from_usage(usage) do
      nil -> retained
      provider_cost -> Map.put(retained, :provider_cost, provider_cost)
    end
  end

  defp detail_count(usage, field, key) do
    case MapAccess.get(usage, field) do
      details when is_map(details) -> Map.get(details, key, Map.get(details, Atom.to_string(key)))
      _ -> nil
    end
  end

  defp normalize_token_counter(nil), do: 0
  defp normalize_token_counter(value), do: normalize_counter(value)

  defp normalize_usage_reported(usage, raw_input, raw_output) do
    reported = MapAccess.get_raw(usage, :usage_reported)

    input? = not is_nil(raw_input) or not is_nil(MapAccess.get_raw(usage, :promptTokenCount))

    output? =
      not is_nil(raw_output) or not is_nil(MapAccess.get_raw(usage, :candidatesTokenCount))

    flags =
      reported
      |> cache_reported_flags()
      |> Map.put(:input, MapAccess.get_raw(reported, :input, input?))
      |> Map.put(:output, MapAccess.get_raw(reported, :output, output?))

    if (is_nil(reported) or is_map(reported)) and
         Enum.all?(flags, fn {_key, flag} -> is_boolean(flag) end) do
      {flags, true}
    else
      {%{input: false, output: false}, false}
    end
  end

  defp cache_reported_flags(reported) when is_map(reported) do
    for key <- [:cache_read, :cache_write],
        Map.has_key?(reported, key) or Map.has_key?(reported, Atom.to_string(key)),
        into: %{} do
      {key, MapAccess.get_raw(reported, key)}
    end
  end

  defp cache_reported_flags(_), do: %{}

  defp boolean_fact_valid?(value), do: value in [nil, true, false]

  defp valid_token_count?(value), do: is_integer(value) and value >= 0

  defp cache_counts_consistent?(read, write, input, includes_cached) do
    with {:ok, read_count} <- raw_count(read),
         {:ok, write_count} <- raw_cache_write_count(write),
         true <- not includes_cached or not is_number(input) or read_count + write_count <= input do
      true
    else
      _ -> false
    end
  end

  defp raw_cache_write_count(groups) when is_map(groups) do
    Enum.reduce_while(groups, {:ok, 0}, fn {_key, value}, {:ok, total} ->
      case raw_count(value) do
        {:ok, count} -> {:cont, {:ok, total + count}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp raw_cache_write_count(value), do: raw_count(value)

  defp raw_count(nil), do: {:ok, 0}

  defp raw_count(value) do
    case safe_to_number(value) do
      {:ok, count} when count >= 0 and (not is_float(value) or value == count) ->
        {:ok, count}

      _ ->
        :error
    end
  end

  @doc false
  @spec normalize_counter(any()) :: any()
  def normalize_counter(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> value
    end
  end

  def normalize_counter(value), do: value

  defp total_tokens_from_usage(usage, input, output, tool_use_input) do
    total = MapAccess.first_present(usage, [:total_tokens, :totalTokenCount])

    case normalize_counter(total) do
      value when is_number(value) -> value
      nil -> safe_total_tokens(input, output, tool_use_input)
      _invalid -> safe_total_tokens(input, output, tool_use_input) || total
    end
  end

  defp safe_total_tokens(input, output, tool_use_input)
       when is_number(input) and is_number(output) and is_number(tool_use_input) do
    input + output + tool_use_input
  end

  defp safe_total_tokens(_input, _output, _tool_use_input), do: nil

  defp detect_input_includes_cached(usage) do
    case Map.get(usage, :input_includes_cached, Map.get(usage, "input_includes_cached")) do
      nil -> detect_input_includes_cached_from_format(usage)
      flag -> flag
    end
  end

  defp detect_input_includes_cached_from_format(usage) do
    has_openai_format =
      detail_count(usage, :prompt_tokens_details, :cached_tokens) != nil or
        detail_count(usage, :input_tokens_details, :cached_tokens) != nil

    has_anthropic_format =
      Map.has_key?(usage, "cache_read_input_tokens") or
        Map.has_key?(usage, :cache_read_input_tokens) or
        Map.has_key?(usage, "cache_creation_input_tokens") or
        Map.has_key?(usage, :cache_creation_input_tokens) or
        Map.has_key?(usage, "cacheReadInputTokens") or
        Map.has_key?(usage, :cacheReadInputTokens) or
        Map.has_key?(usage, "cacheWriteInputTokens") or
        Map.has_key?(usage, :cacheWriteInputTokens) or
        Map.has_key?(usage, "cacheReadInputTokenCount") or
        Map.has_key?(usage, :cacheReadInputTokenCount) or
        Map.has_key?(usage, "cacheWriteInputTokenCount") or
        Map.has_key?(usage, :cacheWriteInputTokenCount)

    cond do
      has_openai_format -> true
      has_anthropic_format -> false
      true -> true
    end
  end

  defp resolve_tool_usage(usage) do
    normalized = Tool.normalize(MapAccess.get(usage, :tool_usage, %{}))

    if map_size(normalized) > 0 do
      normalized
    else
      server = MapAccess.get(usage, :server_tool_use, %{})
      requests = MapAccess.get(server, :web_search_requests)
      sources = MapAccess.get(usage, :num_sources_used)

      cond do
        is_number(requests) and requests > 0 -> Tool.build(:web_search, requests)
        is_number(sources) and sources > 0 -> Tool.build(:web_search, sources, :source)
        true -> %{}
      end
    end
  end

  defp google_gemini_format?(usage) do
    Map.has_key?(usage, "thoughtsTokenCount") or
      Map.has_key?(usage, :thoughtsTokenCount)
  end

  defp get_reasoning_tokens(usage) do
    reasoning =
      detail_count(usage, :completion_tokens_details, :reasoning_tokens) ||
        detail_count(usage, :output_tokens_details, :reasoning_tokens) ||
        detail_count(usage, :output_tokens_details, :thinking_tokens) ||
        MapAccess.get(usage, "reasoning_output_tokens")

    case reasoning do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp cache_write_total(%{} = groups) do
    Enum.reduce(groups, 0, fn {_ttl, count}, total -> total + safe_to_int(count) end)
  end

  defp cache_write_total(value), do: value

  defp cache_count(value, input, includes_cached) do
    if includes_cached, do: clamp_tokens(value, input), else: safe_to_int(value)
  end

  defp raw_cache_read(usage) do
    raw_cache_field(
      usage,
      [
        :cache_read_tokens,
        :cache_read_input_tokens,
        :cacheReadInputTokens,
        :cacheReadInputTokenCount,
        :cached_input,
        :cached_tokens
      ],
      :cached_tokens
    )
  end

  defp raw_cache_write(usage) do
    raw_cache_field(
      usage,
      [
        :cache_write_tokens,
        :cache_creation_tokens,
        :cache_creation_input_tokens,
        :cache_creation,
        :cacheWriteInputTokens,
        :cacheWriteInputTokenCount,
        :cache_write_input_tokens
      ],
      :cache_write_tokens
    )
  end

  defp raw_cache_field(usage, aliases, detail_key) do
    case MapAccess.first_present(usage, aliases) do
      nil ->
        case usage
             |> MapAccess.get_raw(:prompt_tokens_details)
             |> MapAccess.get_raw(detail_key) do
          nil ->
            usage |> MapAccess.get_raw(:input_tokens_details) |> MapAccess.get_raw(detail_key)

          value ->
            value
        end

      value ->
        value
    end
  end

  defp cache_write_groups(usage) do
    case MapAccess.get_raw(usage, :cache_write_tokens_by_ttl) do
      nil ->
        case MapAccess.get_raw(usage, :cache_creation) do
          groups when is_map(groups) -> normalize_cache_write_groups(groups)
          _ -> {nil, true}
        end

      groups when is_map(groups) ->
        normalize_cache_write_groups(groups)

      invalid ->
        {invalid, false}
    end
  end

  defp normalize_cache_write_groups(groups) do
    normalized =
      Map.new(groups, fn {ttl, count} -> {cache_ttl_key(ttl), normalize_counter(count)} end)

    valid? =
      map_size(normalized) == map_size(groups) and
        Enum.all?(normalized, fn {ttl, count} -> is_binary(ttl) and valid_token_count?(count) end)

    {normalized, valid?}
  end

  defp cache_ttl_key(key) when key in [:ephemeral_5m_input_tokens, "ephemeral_5m_input_tokens"],
    do: "5m"

  defp cache_ttl_key(key) when key in [:ephemeral_1h_input_tokens, "ephemeral_1h_input_tokens"],
    do: "1h"

  defp cache_ttl_key(key) when is_atom(key), do: Atom.to_string(key)
  defp cache_ttl_key(key), do: key

  defp safe_to_int(nil), do: 0
  defp safe_to_int(n) when is_integer(n), do: max(n, 0)
  defp safe_to_int(n) when is_float(n), do: max(trunc(n), 0)

  defp safe_to_int(n) when is_binary(n) do
    case normalize_counter(n) do
      value when is_integer(value) -> max(value, 0)
      _ -> 0
    end
  end

  defp safe_to_int(_), do: 0

  defp clamp_tokens(value, max_allowed) when is_number(max_allowed) do
    case safe_to_number(value) do
      {:ok, int} ->
        int
        |> max(0)
        |> min(max(max_allowed, 0))

      _ ->
        0
    end
  end

  defp clamp_tokens(_value, _max_allowed), do: 0

  defp safe_to_number(value) when is_integer(value), do: {:ok, value}
  defp safe_to_number(value) when is_float(value), do: {:ok, trunc(value)}

  defp safe_to_number(value) when is_binary(value) do
    case normalize_counter(value) do
      number when is_integer(number) -> {:ok, number}
      _ -> :error
    end
  end

  defp safe_to_number(_), do: :error
end

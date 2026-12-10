defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.Usage do
  @moduledoc false

  import ReqLLM.Providers.OpenAI.ResponsesAPI.StreamState,
    only: [merge_tool_usage_counts: 2, tool_usage_key: 1, tool_usage_key_from_call_type: 1]

  @doc false
  def normalize_responses_usage(usage, response_data) do
    usage_data = response_usage(response_data)

    reasoning_tokens =
      first_usage_counter(
        [
          usage_data["reasoning_tokens"],
          usage_detail(usage_data, "output_tokens_details", "reasoning_tokens"),
          usage_detail(usage_data, "completion_tokens_details", "reasoning_tokens")
        ],
        0
      )

    cached_tokens =
      first_usage_counter(
        [
          usage_detail(usage_data, "input_tokens_details", "cached_tokens"),
          usage_detail(usage_data, "prompt_tokens_details", "cached_tokens")
        ],
        0
      )

    cache_creation_tokens =
      first_usage_counter(
        [
          usage_detail(usage_data, "input_tokens_details", "cache_write_tokens"),
          usage_detail(usage_data, "prompt_tokens_details", "cache_write_tokens")
        ],
        nil
      )

    reported = %{
      input: not is_nil(Map.get(usage_data, "input_tokens")),
      output: not is_nil(Map.get(usage_data, "output_tokens"))
    }

    usage =
      usage
      |> Map.put(:cached_tokens, cached_tokens)
      |> Map.put(:reasoning_tokens, reasoning_tokens)
      |> Map.put(:usage_reported, reported)
      |> maybe_put_cache_creation_tokens(cache_creation_tokens)
      |> maybe_put_provider_cost(usage_data)
      |> maybe_mark_invalid_usage_details(usage_data)

    tool_call_counts = extract_tool_call_counts(response_data)

    if map_size(tool_call_counts) > 0 do
      merge_tool_usage_counts(usage, tool_call_counts)
    else
      usage
    end
  end

  defp maybe_put_cache_creation_tokens(usage, nil), do: usage

  defp maybe_put_cache_creation_tokens(usage, tokens),
    do: Map.put(usage, :cache_creation_tokens, tokens)

  # Gateways such as LiteLLM report the request's charge in `usage.cost`.
  defp maybe_put_provider_cost(usage, usage_data) do
    case ReqLLM.Usage.ProviderCost.from_usage(usage_data) do
      nil -> usage
      provider_cost -> Map.put(usage, :provider_cost, provider_cost)
    end
  end

  # The Responses API returns "completed" status even when the model refused or
  # called tools, so both are read from the output instead.
  @doc false
  def determine_finish_reason(body, tool_calls, refusals) do
    case body["status"] do
      "completed" ->
        cond do
          refusals != [] -> :content_filter
          tool_calls != [] -> :tool_calls
          true -> :stop
        end

      "incomplete" ->
        reason = get_in(body, ["incomplete_details", "reason"]) || "length"
        normalize_finish_reason(reason)

      _ ->
        :stop
    end
  end

  defp extract_tool_call_counts(response_data) do
    output_counts = count_tool_calls_from_output(response_data)
    usage_counts = extract_tool_calls_from_usage(response_data)
    merge_tool_counts(output_counts, usage_counts)
  end

  defp count_tool_calls_from_output(response_data) do
    output = response_data["output"] || []

    Enum.reduce(output, %{}, fn item, acc ->
      item_type = item["type"]

      if is_binary(item_type) do
        tool = tool_usage_key_from_call_type(item_type)

        if tool do
          Map.update(acc, tool, 1, &(&1 + 1))
        else
          acc
        end
      else
        acc
      end
    end)
  end

  defp extract_tool_calls_from_usage(response_data) do
    usage = response_usage(response_data)

    details =
      Map.get(usage, "server_side_tool_usage_details") ||
        Map.get(usage, "server_side_tool_usage") ||
        %{}

    server_tool_use = Map.get(usage, "server_tool_use") || %{}

    counts_from_details = extract_tool_counts_from_map(details, "_calls")
    counts_from_requests = extract_tool_counts_from_map(server_tool_use, "_requests")
    merge_tool_counts(counts_from_details, counts_from_requests)
  end

  @doc false
  def response_usage(%{"usage" => usage}) when is_map(usage), do: usage
  def response_usage(_response_data), do: %{}

  @doc false
  def terminal_response(%{"response" => response}) when is_map(response), do: response
  def terminal_response(_data), do: %{}

  @doc false
  def response_token_usage(usage) do
    input = first_usage_counter([Map.get(usage, "input_tokens")], 0)
    output = first_usage_counter([Map.get(usage, "output_tokens")], 0)

    total =
      first_usage_counter([Map.get(usage, "total_tokens")], response_total_tokens(input, output))

    %{input_tokens: input, output_tokens: output, total_tokens: total}
  end

  defp response_total_tokens(input, output) when is_number(input) and is_number(output),
    do: input + output

  defp response_total_tokens(_input, _output), do: nil

  defp first_usage_counter(values, default) do
    case Enum.find(values, &(not is_nil(&1))) do
      nil -> default
      value -> ReqLLM.Usage.Normalize.normalize_counter(value)
    end
  end

  defp usage_detail(usage, key, field) do
    case Map.get(usage, key) do
      details when is_map(details) -> Map.get(details, field)
      _ -> nil
    end
  end

  defp maybe_mark_invalid_usage_details(usage, usage_data) do
    valid_maps? =
      Enum.all?(
        [
          "input_tokens_details",
          "output_tokens_details",
          "prompt_tokens_details",
          "completion_tokens_details",
          "server_side_tool_usage_details",
          "server_side_tool_usage",
          "server_tool_use"
        ],
        fn key ->
          value = Map.get(usage_data, key)
          is_nil(value) or is_map(value)
        end
      )

    valid_counts? =
      valid_tool_counts?(Map.get(usage_data, "server_side_tool_usage_details"), "_calls") and
        valid_tool_counts?(Map.get(usage_data, "server_side_tool_usage"), "_calls") and
        valid_tool_counts?(Map.get(usage_data, "server_tool_use"), "_requests")

    if valid_maps? and valid_counts?,
      do: usage,
      else: Map.put(usage, :billing_usage_complete, false)
  end

  defp valid_tool_counts?(nil, _suffix), do: true

  defp valid_tool_counts?(counts, suffix) when is_map(counts) do
    Enum.all?(counts, fn {key, value} ->
      key = tool_count_key(key)
      count = ReqLLM.Usage.Normalize.normalize_counter(value)

      not is_binary(key) or not String.ends_with?(key, suffix) or
        (is_number(count) and count >= 0)
    end)
  end

  defp valid_tool_counts?(_counts, _suffix), do: false

  defp extract_tool_counts_from_map(map, suffix) when is_map(map) and is_binary(suffix) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      key_string = tool_count_key(key)
      count = ReqLLM.Usage.Normalize.normalize_counter(value)

      cond do
        not is_binary(key_string) or not String.ends_with?(key_string, suffix) ->
          acc

        not (is_number(count) and count > 0) ->
          acc

        true ->
          base = String.replace_suffix(key_string, suffix, "")
          tool = tool_usage_key(base)
          update_tool_count(acc, tool, count)
      end
    end)
  end

  defp extract_tool_counts_from_map(_map, _suffix), do: %{}

  defp tool_count_key(key) when is_binary(key), do: key
  defp tool_count_key(key) when is_atom(key), do: Atom.to_string(key)
  defp tool_count_key(_key), do: nil

  defp merge_tool_counts(left, right) when is_map(left) and is_map(right) do
    Enum.reduce(right, left, fn {tool, count}, acc ->
      update_tool_count(acc, tool, count)
    end)
  end

  defp merge_tool_counts(left, _right), do: left

  defp update_tool_count(counts, nil, _count), do: counts

  defp update_tool_count(counts, tool, count)
       when is_map(counts) and is_number(count) and count > 0 do
    existing = Map.get(counts, tool, 0)
    Map.put(counts, tool, max(existing, count))
  end

  defp update_tool_count(counts, _tool, _count), do: counts

  @doc false
  def normalize_finish_reason("stop"), do: :stop
  def normalize_finish_reason("length"), do: :length
  def normalize_finish_reason("max_tokens"), do: :length
  def normalize_finish_reason("max_output_tokens"), do: :length
  def normalize_finish_reason("tool_calls"), do: :tool_calls
  def normalize_finish_reason("content_filter"), do: :content_filter
  def normalize_finish_reason(_), do: :error
end

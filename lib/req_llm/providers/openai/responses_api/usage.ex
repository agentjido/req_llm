defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.Usage do
  @moduledoc false

  @tool_usage_type_atoms %{
    "web_search" => :web_search,
    "web_search_preview" => :web_search_preview,
    "file_search" => :file_search,
    "mcp" => :mcp,
    "x_search" => :x_search,
    "code_interpreter" => :code_interpreter
  }

  # Client functions are executed by the caller, not supplier-hosted tools.
  @spec tool_usage_key_from_call_type(String.t()) :: atom() | String.t() | nil
  def tool_usage_key_from_call_type("function_call"), do: nil

  def tool_usage_key_from_call_type(call_type) when is_binary(call_type) do
    if String.ends_with?(call_type, "_call") do
      base = String.replace_suffix(call_type, "_call", "")
      tool_usage_key(base)
    end
  end

  defp tool_usage_key(base_type) when is_binary(base_type) do
    Map.get(@tool_usage_type_atoms, base_type, base_type)
  end

  @spec merge_tool_usage_counts(term(), term()) :: term()
  def merge_tool_usage_counts(usage, counts) when is_map(usage) and is_map(counts) do
    Enum.reduce(counts, usage, fn {tool, count}, acc ->
      merge_tool_usage_count(acc, tool, count)
    end)
  end

  def merge_tool_usage_counts(usage, _counts), do: usage

  defp merge_tool_usage_count(usage, tool, count)
       when is_map(usage) and is_number(count) and count > 0 do
    tool_usage = Map.get(usage, :tool_usage) || %{}
    existing = tool_usage_entry(tool_usage, tool) || %{}
    existing_count = Map.get(existing, :count) || 0
    final_count = max(existing_count, count)
    key = tool_usage_key_for_merge(tool_usage, tool)
    updated_tool_usage = Map.put(tool_usage, key, %{count: final_count, unit: :call})
    Map.put(usage, :tool_usage, updated_tool_usage)
  end

  defp merge_tool_usage_count(usage, _tool, _count), do: usage

  defp tool_usage_entry(tool_usage, tool) when is_map(tool_usage) do
    cond do
      Map.has_key?(tool_usage, tool) ->
        Map.get(tool_usage, tool)

      is_atom(tool) and Map.has_key?(tool_usage, Atom.to_string(tool)) ->
        Map.get(tool_usage, Atom.to_string(tool))

      is_binary(tool) ->
        atom_key = Map.get(@tool_usage_type_atoms, tool)

        if atom_key && Map.has_key?(tool_usage, atom_key) do
          Map.get(tool_usage, atom_key)
        end

      true ->
        nil
    end
  end

  defp tool_usage_entry(_tool_usage, _tool), do: nil

  defp tool_usage_key_for_merge(tool_usage, tool) when is_map(tool_usage) do
    cond do
      Map.has_key?(tool_usage, tool) ->
        tool

      is_atom(tool) and Map.has_key?(tool_usage, Atom.to_string(tool)) ->
        Atom.to_string(tool)

      is_binary(tool) ->
        atom_key = Map.get(@tool_usage_type_atoms, tool)

        if atom_key && Map.has_key?(tool_usage, atom_key) do
          atom_key
        else
          tool
        end

      true ->
        tool
    end
  end

  @spec normalize_responses_usage(map(), map()) :: map()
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

    reported =
      put_cache_reported(
        %{
          input: not is_nil(Map.get(usage_data, "input_tokens")),
          output: not is_nil(Map.get(usage_data, "output_tokens"))
        },
        response_data,
        usage_data
      )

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

  # cache_read and cache_write say whether the usage object held the count, at
  # any value including zero. A response with no usage object leaves them out.
  defp put_cache_reported(reported, %{"usage" => usage}, usage_data) when is_map(usage) do
    Map.merge(reported, %{
      cache_read: usage_detail_present?(usage_data, "cached_tokens"),
      cache_write: usage_detail_present?(usage_data, "cache_write_tokens")
    })
  end

  defp put_cache_reported(reported, _response_data, _usage_data), do: reported

  defp usage_detail_present?(usage_data, field) do
    Enum.any?(["input_tokens_details", "prompt_tokens_details"], fn details ->
      not is_nil(usage_detail(usage_data, details, field))
    end)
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

  @spec response_usage(term()) :: map()
  def response_usage(%{"usage" => usage}) when is_map(usage), do: usage
  def response_usage(_response_data), do: %{}

  @spec response_token_usage(map()) :: %{
          input_tokens: term(),
          output_tokens: term(),
          total_tokens: term()
        }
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
end

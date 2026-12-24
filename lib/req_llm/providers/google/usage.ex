defmodule ReqLLM.Providers.Google.Usage do
  @moduledoc false

  @spec extract_fallback_image_usage(map()) :: {:ok, map()} | {:error, :no_usage_found}
  def extract_fallback_image_usage(body) do
    image_usage = google_image_usage(body)

    if map_size(image_usage) > 0 do
      {:ok, %{image_usage: image_usage}}
    else
      {:error, :no_usage_found}
    end
  end

  @spec normalize_google_usage(term()) :: map()
  def normalize_google_usage(usage_metadata) do
    google_usage_from_metadata(usage_metadata)
  end

  defp google_usage_from_metadata(usage_metadata) when is_map(usage_metadata) do
    input =
      google_metadata_count(usage_metadata, "promptTokenCount") ||
        google_token_details_count(usage_metadata["promptTokensDetails"]) ||
        0

    total = google_metadata_count(usage_metadata, "totalTokenCount")
    reasoning = google_metadata_count(usage_metadata, "thoughtsTokenCount") || 0
    tool_use_input = google_metadata_count(usage_metadata, "toolUsePromptTokenCount") || 0
    cached = google_metadata_count(usage_metadata, "cachedContentTokenCount") || 0
    candidates = google_metadata_count(usage_metadata, "candidatesTokenCount")
    output = google_output_tokens(candidates, reasoning, total, input, tool_use_input)

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: total || input + output + tool_use_input,
      cached_tokens: cached,
      reasoning_tokens: reasoning,
      tool_use_input_tokens: tool_use_input
    }
    |> put_google_cache_reported(usage_metadata)
  end

  defp google_usage_from_metadata(_usage_metadata), do: google_zero_usage()

  # Google leaves a zero count out of its JSON, so whether the usage held
  # cachedContentTokenCount is recorded beside the defaulted counter. An invalid
  # value leaves the fact out. Google reports no cache write count.
  defp put_google_cache_reported(usage, usage_metadata) do
    case google_cache_read_reported(usage_metadata) do
      nil -> usage
      reported -> Map.put(usage, :usage_reported, %{cache_read: reported})
    end
  end

  defp google_cache_read_reported(usage_metadata) when is_map(usage_metadata) do
    cond do
      not Map.has_key?(usage_metadata, "cachedContentTokenCount") -> false
      google_metadata_count(usage_metadata, "cachedContentTokenCount") -> true
      true -> nil
    end
  end

  defp google_cache_read_reported(_usage_metadata), do: nil

  # The OpenAI-format parser reads the converted usage, where a cache read Google
  # left out and a zero one look alike. Carry the fact from Google's own usage.
  @spec put_google_cache_fact(ReqLLM.Response.t(), term()) :: ReqLLM.Response.t()
  def put_google_cache_fact(%ReqLLM.Response{usage: usage} = response, body)
      when is_map(usage) do
    reported =
      usage
      |> Map.get(:usage_reported, %{})
      |> Map.drop([:cache_read, :cache_write])

    reported =
      case google_cache_read_reported(google_usage_metadata(body)) do
        nil -> reported
        cache_read -> Map.put(reported, :cache_read, cache_read)
      end

    %{response | usage: Map.put(usage, :usage_reported, reported)}
  end

  def put_google_cache_fact(response, _body), do: response

  defp google_usage_metadata(%{"usageMetadata" => usage_metadata}), do: usage_metadata
  defp google_usage_metadata(_body), do: nil

  defp google_metadata_count(usage_metadata, key) do
    case Map.get(usage_metadata, key) do
      count when is_integer(count) and count >= 0 -> count
      _ -> nil
    end
  end

  defp google_token_details_count(details) when is_list(details) do
    Enum.reduce(details, nil, fn detail, total ->
      case detail do
        %{"tokenCount" => count} when is_integer(count) and count >= 0 ->
          add_google_token_count(total, count)

        _ ->
          total
      end
    end)
  end

  defp google_token_details_count(_details), do: nil

  defp add_google_token_count(nil, count), do: count
  defp add_google_token_count(total, count), do: total + count

  defp google_output_tokens(candidates, reasoning, _total, _input, _tool_use_input)
       when is_integer(candidates) do
    candidates + reasoning
  end

  defp google_output_tokens(_candidates, _reasoning, total, input, tool_use_input)
       when is_integer(total) do
    max(0, total - input - tool_use_input)
  end

  defp google_output_tokens(_candidates, reasoning, _total, _input, _tool_use_input)
       when reasoning > 0 do
    reasoning
  end

  defp google_output_tokens(_candidates, _reasoning, _total, _input, _tool_use_input), do: 0

  defp google_zero_usage do
    %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      tool_use_input_tokens: 0
    }
  end

  @spec google_tool_usage(map(), LLMDB.Model.t() | map() | nil) :: map()
  def google_tool_usage(body, model) do
    queries =
      body
      |> Map.get("candidates", [])
      |> Enum.flat_map(fn candidate ->
        case get_in(candidate, ["groundingMetadata", "webSearchQueries"]) do
          queries when is_list(queries) -> queries
          _ -> []
        end
      end)

    if queries == [] do
      %{}
    else
      unit = ReqLLM.Pricing.tool_unit(model, :web_search)

      count =
        case unit do
          :query -> length(queries)
          "query" -> length(queries)
          _ -> 1
        end

      ReqLLM.Usage.Tool.build(:web_search, count, unit)
    end
  end

  @spec google_image_usage(map()) :: map()
  def google_image_usage(body) when is_map(body) do
    candidates = Map.get(body, "candidates", [])

    count =
      Enum.reduce(candidates, 0, fn candidate, acc ->
        parts = get_in(candidate, ["content", "parts"]) || []
        acc + ReqLLM.Usage.Image.count_inline_parts(parts)
      end)

    ReqLLM.Usage.Image.build_generated(count)
  end

  @spec maybe_put_image_usage(map(), map()) :: map()
  def maybe_put_image_usage(usage, image_usage) do
    if map_size(image_usage) > 0 do
      Map.put(usage, :image_usage, image_usage)
    else
      usage
    end
  end
end

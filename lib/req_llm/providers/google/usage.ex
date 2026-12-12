defmodule ReqLLM.Providers.Google.Usage do
  @moduledoc false

  alias ReqLLM.Providers.Google.InteractionsAPI

  def extract_usage(%ReqLLM.Response{usage: usage}, _model) when is_map(usage), do: {:ok, usage}

  def extract_usage(body, model) when is_map(body) do
    case body do
      %{"usageMetadata" => usage_metadata} ->
        usage = normalize_google_usage(usage_metadata)
        tool_usage = google_tool_usage(body, model)
        image_usage = google_image_usage(body)

        usage =
          usage
          |> Map.put(:tool_usage, tool_usage)
          |> maybe_put_image_usage(image_usage)

        {:ok, usage}

      %{"usage" => _} ->
        if InteractionsAPI.interactions_usage_body?(body) do
          InteractionsAPI.extract_usage(body, model)
        else
          extract_fallback_image_usage(body)
        end

      _ ->
        extract_fallback_image_usage(body)
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  defp extract_fallback_image_usage(body) do
    image_usage = google_image_usage(body)

    if map_size(image_usage) > 0 do
      {:ok, %{image_usage: image_usage}}
    else
      {:error, :no_usage_found}
    end
  end

  @doc false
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
  end

  defp google_usage_from_metadata(_usage_metadata), do: google_zero_usage()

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

  @doc false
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

  @doc false
  def google_image_usage(body) when is_map(body) do
    candidates = Map.get(body, "candidates", [])

    count =
      Enum.reduce(candidates, 0, fn candidate, acc ->
        parts = get_in(candidate, ["content", "parts"]) || []
        acc + ReqLLM.Usage.Image.count_inline_parts(parts)
      end)

    ReqLLM.Usage.Image.build_generated(count)
  end

  @doc false
  def maybe_put_image_usage(usage, image_usage) do
    if map_size(image_usage) > 0 do
      Map.put(usage, :image_usage, image_usage)
    else
      usage
    end
  end

  @doc false
  def convert_google_usage(usage) when is_map(usage) do
    normalized = normalize_google_usage(usage)

    base = %{
      "prompt_tokens" => normalized.input_tokens,
      "completion_tokens" => normalized.output_tokens,
      "total_tokens" => normalized.total_tokens,
      "tool_use_input_tokens" => normalized.tool_use_input_tokens
    }

    base =
      if normalized.reasoning_tokens > 0 do
        Map.put(base, "completion_tokens_details", %{
          "reasoning_tokens" => normalized.reasoning_tokens
        })
      else
        base
      end

    if normalized.cached_tokens > 0 do
      Map.put(base, "prompt_tokens_details", %{"cached_tokens" => normalized.cached_tokens})
    else
      base
    end
  end

  def convert_google_usage(_),
    do: %{"prompt_tokens" => 0, "completion_tokens" => 0, "total_tokens" => 0}

  @doc false
  def convert_google_usage_for_streaming(nil),
    do: %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      tool_use_input_tokens: 0
    }

  def convert_google_usage_for_streaming(usage_metadata) do
    normalize_google_usage(usage_metadata)
  end
end

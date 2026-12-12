defmodule ReqLLM.Providers.Google.Usage do
  @moduledoc false

  alias ReqLLM.Providers.Google.InteractionsAPI

  def extract_usage(%ReqLLM.Response{usage: usage}, _model) when is_map(usage), do: {:ok, usage}

  def extract_usage(%{"usageMetadata" => metadata} = body, model) do
    usage =
      metadata
      |> normalize_google_usage()
      |> Map.put(:tool_usage, google_tool_usage(body, model))
      |> maybe_put_image_usage(google_image_usage(body))

    {:ok, usage}
  end

  def extract_usage(%{"usage" => _} = body, model) do
    if InteractionsAPI.interactions_usage_body?(body),
      do: InteractionsAPI.extract_usage(body, model),
      else: extract_fallback_image_usage(body)
  end

  def extract_usage(body, _) when is_map(body), do: extract_fallback_image_usage(body)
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
  def normalize_google_usage(usage_metadata) when is_map(usage_metadata) do
    input =
      google_metadata_count(usage_metadata, "promptTokenCount") ||
        google_token_details_count(usage_metadata["promptTokensDetails"])

    total = google_metadata_count(usage_metadata, "totalTokenCount")
    reasoning = google_metadata_count(usage_metadata, "thoughtsTokenCount") || 0
    tool_use_input = google_metadata_count(usage_metadata, "toolUsePromptTokenCount") || 0
    cached = google_metadata_count(usage_metadata, "cachedContentTokenCount") || 0
    candidates = google_metadata_count(usage_metadata, "candidatesTokenCount")

    output =
      cond do
        is_integer(candidates) -> candidates + reasoning
        is_integer(total) -> max(0, total - input - tool_use_input)
        true -> reasoning
      end

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: total || input + output + tool_use_input,
      cached_tokens: cached,
      reasoning_tokens: reasoning,
      tool_use_input_tokens: tool_use_input
    }
  end

  def normalize_google_usage(_) do
    %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      tool_use_input_tokens: 0
    }
  end

  defp google_metadata_count(usage_metadata, key) do
    case Map.get(usage_metadata, key) do
      count when is_integer(count) and count >= 0 -> count
      _ -> nil
    end
  end

  defp google_token_details_count(details) when is_list(details) do
    Enum.reduce(details, 0, fn
      %{"tokenCount" => count}, total when is_integer(count) and count >= 0 -> total + count
      _, total -> total
    end)
  end

  defp google_token_details_count(_), do: 0

  @doc false
  def google_tool_usage(body, model) do
    count =
      Enum.reduce(Map.get(body, "candidates", []), 0, fn candidate, acc ->
        case get_in(candidate, ["groundingMetadata", "webSearchQueries"]) do
          queries when is_list(queries) -> acc + length(queries)
          _ -> acc
        end
      end)

    if count > 0 do
      unit = ReqLLM.Pricing.tool_unit(model, :web_search)

      ReqLLM.Usage.Tool.build(
        :web_search,
        if(unit in [:query, "query"], do: count, else: 1),
        unit
      )
    else
      %{}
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
  def convert_google_usage_for_streaming(usage_metadata) do
    normalize_google_usage(usage_metadata)
  end
end

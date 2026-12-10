defmodule ReqLLM.Providers.Anthropic.Usage do
  @moduledoc false

  def extract_usage(body, _model) when is_map(body) do
    case body do
      %{"usage" => usage} ->
        usage = maybe_add_anthropic_tool_usage(usage)
        {:ok, usage}

      _ ->
        {:error, :no_usage_found}
    end
  end

  def extract_usage(_, _), do: {:error, :invalid_body}

  defp maybe_add_anthropic_tool_usage(usage) when is_map(usage) do
    server_tool_use = Map.get(usage, "server_tool_use", %{})

    web_search = Map.get(server_tool_use, "web_search_requests")

    web_fetch = Map.get(server_tool_use, "web_fetch_requests")

    tool_search = Map.get(server_tool_use, "tool_search_requests")

    usage
    |> maybe_put_tool_usage(:web_search, web_search)
    |> maybe_put_tool_usage(:web_fetch, web_fetch)
    |> maybe_put_tool_usage(:tool_search, tool_search)
  end

  defp maybe_add_anthropic_tool_usage(usage), do: usage

  defp maybe_put_tool_usage(usage, tool, count) when is_number(count) and count > 0 do
    tool_usage = Map.get(usage, :tool_usage, %{})
    updated_tool_usage = Map.merge(tool_usage, ReqLLM.Usage.Tool.build(tool, count))
    Map.put(usage, :tool_usage, updated_tool_usage)
  end

  defp maybe_put_tool_usage(usage, _tool, _count), do: usage
end

defmodule ReqLLM.Providers.Anthropic.PromptCaching do
  @moduledoc false

  import ReqLLM.Providers.Anthropic.Shared, only: [get_option: 2, get_option: 3]

  require Logger

  @doc false
  def has_prompt_caching?(opts) do
    get_option(opts, :anthropic_prompt_cache, false) == true
  end

  @doc false
  def cache_control_meta(opts) do
    case get_option(opts, :anthropic_prompt_cache_ttl) do
      nil -> %{type: "ephemeral"}
      ttl -> %{type: "ephemeral", ttl: ttl}
    end
  end

  @doc false
  def maybe_apply_prompt_caching(body, opts) do
    if has_prompt_caching?(opts) do
      cache_meta = cache_control_meta(opts)

      body
      |> maybe_cache_tools(cache_meta)
      |> maybe_cache_system(cache_meta)
      |> maybe_cache_message(cache_meta, opts)
    else
      body
    end
  end

  # The breakpoint goes on the last tool that loads into context. Deferred
  # tools (`defer_loading: true`) never enter the cached prefix, and the API
  # rejects a deferred tool that carries `cache_control`.
  defp maybe_cache_tools(body, cache_meta) do
    case Map.get(body, :tools) do
      tools when is_list(tools) and tools != [] ->
        case Enum.find_index(Enum.reverse(tools), &(not deferred_tool?(&1))) do
          nil ->
            body

          from_end ->
            updated = List.update_at(tools, -1 - from_end, &put_cache_control(&1, cache_meta))
            Map.put(body, :tools, updated)
        end

      _ ->
        body
    end
  end

  defp deferred_tool?(tool),
    do: Map.get(tool, :defer_loading) == true or Map.get(tool, "defer_loading") == true

  defp put_cache_control(tool, cache_meta) do
    if Map.has_key?(tool, :cache_control) or Map.has_key?(tool, "cache_control"),
      do: tool,
      else: Map.put(tool, :cache_control, cache_meta)
  end

  defp maybe_cache_system(%{system: system} = body, cache_meta)
       when is_binary(system) or is_list(system) do
    %{body | system: cache_content(system, cache_meta)}
  end

  defp maybe_cache_system(body, _cache_meta), do: body

  defp cache_content(text, cache_meta) when is_binary(text),
    do: [%{type: "text", text: text, cache_control: cache_meta}]

  defp cache_content(blocks, cache_meta) when is_list(blocks),
    do: List.update_at(blocks, -1, &put_cache_control(&1, cache_meta))

  defp cache_content(nil, _cache_meta), do: nil

  defp cache_content(other, _cache_meta) do
    Logger.debug("Unexpected content type for message cache_control injection: #{inspect(other)}")
    other
  end

  defp maybe_cache_message(body, cache_meta, opts) do
    case get_option(opts, :anthropic_cache_messages, false) do
      true -> do_cache_message_at(body, cache_meta, -1)
      offset when is_integer(offset) -> do_cache_message_at(body, cache_meta, offset)
      _ -> body
    end
  end

  defp do_cache_message_at(body, cache_meta, offset) do
    messages = Map.get(body, :messages) || []
    count = length(messages)
    index = if offset < 0, do: count + offset, else: offset

    if index < 0 or index >= count do
      body
    else
      Map.put(
        body,
        :messages,
        List.update_at(messages, index, &add_cache_to_message_content(&1, cache_meta))
      )
    end
  end

  defp add_cache_to_message_content(msg, cache_meta) do
    updated_content = cache_content(Map.get(msg, :content), cache_meta)

    # Preserve key type (atom or string)
    if Map.has_key?(msg, :content) do
      Map.put(msg, :content, updated_content)
    else
      Map.put(msg, "content", updated_content)
    end
  end
end

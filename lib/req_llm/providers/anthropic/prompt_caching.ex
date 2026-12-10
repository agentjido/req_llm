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
            index = length(tools) - 1 - from_end

            Map.put(
              body,
              :tools,
              List.update_at(tools, index, &put_cache_control(&1, cache_meta))
            )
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

  defp maybe_cache_system(body, cache_meta) do
    case Map.get(body, :system) do
      system when is_binary(system) ->
        content_block = %{
          type: "text",
          text: system,
          cache_control: cache_meta
        }

        Map.put(body, :system, [content_block])

      system when is_list(system) and system != [] ->
        updated_system =
          system
          |> Enum.reverse()
          |> case do
            [last | rest] ->
              updated_last =
                if Map.has_key?(last, :cache_control) or Map.has_key?(last, "cache_control") do
                  last
                else
                  Map.put(last, :cache_control, cache_meta)
                end

              Enum.reverse([updated_last | rest])

            [] ->
              []
          end

        Map.put(body, :system, updated_system)

      _ ->
        body
    end
  end

  defp maybe_cache_message(body, cache_meta, opts) do
    case get_option(opts, :anthropic_cache_messages, false) do
      false ->
        body

      true ->
        # true is alias for -1 (last message)
        do_cache_message_at(body, cache_meta, -1)

      offset when is_integer(offset) ->
        do_cache_message_at(body, cache_meta, offset)

      _ ->
        body
    end
  end

  defp do_cache_message_at(body, cache_meta, offset) do
    # Handle nil explicitly (Map.get default only applies when key is absent)
    messages = Map.get(body, :messages, []) || []
    len = length(messages)

    # Standard negative indexing: -1 = last, -2 = second-to-last, etc.
    # Non-negative: 0 = first, 1 = second, etc.
    index = if offset < 0, do: len + offset, else: offset

    # Bounds check - silently return unchanged if out of bounds
    if index < 0 or index >= len do
      body
    else
      {before, [target | after_list]} = Enum.split(messages, index)
      updated = add_cache_to_message_content(target, cache_meta)
      Map.put(body, :messages, before ++ [updated | after_list])
    end
  end

  defp add_cache_to_message_content(msg, cache_meta) do
    content = Map.get(msg, :content)

    updated_content =
      case content do
        # String content - convert to content block with cache_control
        text when is_binary(text) ->
          [%{type: "text", text: text, cache_control: cache_meta}]

        # List content - add cache_control to last block
        blocks when is_list(blocks) and blocks != [] ->
          blocks
          |> Enum.reverse()
          |> case do
            [last | rest] ->
              updated_last =
                if Map.has_key?(last, :cache_control) or Map.has_key?(last, "cache_control") do
                  last
                else
                  Map.put(last, :cache_control, cache_meta)
                end

              Enum.reverse([updated_last | rest])

            [] ->
              []
          end

        # Expected empty cases - return as-is
        nil ->
          nil

        [] ->
          []

        # Unexpected type - log and return as-is
        other ->
          Logger.debug(
            "Unexpected content type for message cache_control injection: #{inspect(other)}"
          )

          other
      end

    # Preserve key type (atom or string)
    if Map.has_key?(msg, :content) do
      Map.put(msg, :content, updated_content)
    else
      Map.put(msg, "content", updated_content)
    end
  end
end

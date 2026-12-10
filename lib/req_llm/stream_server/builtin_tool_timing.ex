defmodule ReqLLM.StreamServer.BuiltinToolTiming do
  @moduledoc false

  alias ReqLLM.MapAccess

  # Captures `:added → :done` wall-clock timestamps for server-side
  # builtin tool calls (e.g. web_search_call on the Responses API).
  # Paired chunks carry the same call id: the `:meta` chunk with
  # `builtin_tool_started.id` records the start, the `:tool_call` chunk
  # with `builtin? == true` records the end.
  @doc false
  @spec update(map(), term()) :: map()
  def update(timing, %ReqLLM.StreamChunk{type: :meta, metadata: meta})
      when is_map(meta) do
    case MapAccess.get(meta, :builtin_tool_started) do
      started when is_map(started) ->
        id = MapAccess.get(started, :id)
        t = MapAccess.get(started, :started_at_unix_nano)

        if not is_nil(id) and is_integer(t) do
          Map.update(timing, id, %{start_unix_nano: t}, &Map.put(&1, :start_unix_nano, t))
        else
          timing
        end

      _ ->
        timing
    end
  end

  def update(timing, %ReqLLM.StreamChunk{type: :tool_call, metadata: meta})
      when is_map(meta) do
    id = MapAccess.get(meta, :id)
    t = MapAccess.get(meta, :done_at_unix_nano)

    if MapAccess.get(meta, :builtin?) == true and not is_nil(id) and is_integer(t) do
      Map.update(timing, id, %{end_unix_nano: t}, &Map.put(&1, :end_unix_nano, t))
    else
      timing
    end
  end

  def update(timing, _chunk), do: timing
end

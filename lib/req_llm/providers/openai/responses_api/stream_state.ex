defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.StreamState do
  @moduledoc false

  @tool_usage_type_atoms %{
    "web_search" => :web_search,
    "web_search_preview" => :web_search_preview,
    "file_search" => :file_search,
    "mcp" => :mcp,
    "x_search" => :x_search,
    "code_interpreter" => :code_interpreter
  }
  @tool_call_atom_keys %{
    "web_search_call" => :web_search_call,
    "web_search_preview_call" => :web_search_preview_call,
    "file_search_call" => :file_search_call,
    "mcp_call" => :mcp_call,
    "x_search_call" => :x_search_call
  }
  @assistant_phases ["commentary", "final_answer"]
  @text_delta_events ["response.output_text.delta", "response.refusal.delta"]

  def init_stream_state do
    %{
      tool_call_ids: %{},
      usage_emitted?: false,
      emitted_tool_call_indexes: MapSet.new(),
      argument_fragment_indexes: MapSet.new(),
      text_delta_indexes: MapSet.new(),
      message_phases: %{}
    }
  end

  @doc false
  def ensure_stream_state(nil), do: init_stream_state()

  def ensure_stream_state(state) when is_map(state) do
    state
    |> Map.put_new(:tool_call_ids, %{})
    |> Map.put_new(:usage_emitted?, false)
    |> Map.put_new(:emitted_tool_call_indexes, MapSet.new())
    |> Map.put_new(:argument_fragment_indexes, MapSet.new())
    |> Map.put_new(:text_delta_indexes, MapSet.new())
    |> Map.put_new(:message_phases, %{})
  end

  @doc false
  def track_emitted_tool_call_chunks(state, chunks, event_type, data) do
    chunks
    |> Enum.reduce(track_text_delta_event(state, event_type, data), fn
      %ReqLLM.StreamChunk{type: :tool_call, metadata: metadata}, acc ->
        index = metadata[:index] || metadata["index"] || 0
        indexes = Map.get(acc, :emitted_tool_call_indexes, MapSet.new())
        %{acc | emitted_tool_call_indexes: MapSet.put(indexes, index)}

      %ReqLLM.StreamChunk{type: :meta, metadata: %{tool_call_args: %{index: index}}}, acc ->
        indexes = Map.get(acc, :argument_fragment_indexes, MapSet.new())
        %{acc | argument_fragment_indexes: MapSet.put(indexes, index)}

      _chunk, acc ->
        acc
    end)
  end

  defp track_text_delta_event(state, event_type, data)
       when event_type in @text_delta_events and is_map(data) do
    index = stream_output_index(data)
    delta = data["delta"] || data[:delta] || ""

    if delta == "" do
      state
    else
      indexes = Map.get(state, :text_delta_indexes, MapSet.new())
      %{state | text_delta_indexes: MapSet.put(indexes, index)}
    end
  end

  defp track_text_delta_event(state, _event_type, _data), do: state

  @doc false
  def stream_event_type(%{data: data} = event) when is_map(data) do
    type = Map.get(event, :event) || data["event"] || data["type"]
    {type, data}
  end

  def stream_event_type(_event), do: {nil, nil}

  @doc false
  def track_tool_call(state, "response.output_item.added", %{"item" => item})
      when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  def track_tool_call(state, "response.output_item.added", %{item: item}) when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  def track_tool_call(state, "response.output_item.done", %{"item" => item}) when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  def track_tool_call(state, "response.output_item.done", %{item: item}) when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  def track_tool_call(state, event_type, data) when is_binary(event_type) and is_map(data) do
    case tool_call_type_from_event(event_type) do
      nil ->
        state

      call_type ->
        tool = tool_usage_key_from_call_type(call_type)
        maybe_add_tool_call_id(state, tool, extract_tool_call_id(data, call_type))
    end
  end

  def track_tool_call(state, _event_type, _data), do: state

  @doc false
  def track_message_phase(state, "response.output_item.added", data) when is_map(data) do
    item = data["item"] || data[:item]

    with %{} <- item,
         "message" <- item["type"] || item[:type],
         phase when phase in @assistant_phases <- item["phase"] || item[:phase] do
      %{state | message_phases: Map.put(state.message_phases, stream_output_index(data), phase)}
    else
      _ -> state
    end
  end

  def track_message_phase(state, _event_type, _data), do: state

  @doc false
  def stamp_text_phase(chunks, event_type, data, state)
      when event_type in @text_delta_events and is_map(data) do
    index = stream_output_index(data)

    case Map.fetch(state.message_phases, index) do
      {:ok, phase} -> Enum.map(chunks, &put_text_phase(&1, phase, index))
      :error -> chunks
    end
  end

  def stamp_text_phase(chunks, _event_type, _data, _state), do: chunks

  defp put_text_phase(%ReqLLM.StreamChunk{type: :content} = chunk, phase, index) do
    %{chunk | metadata: Map.merge(chunk.metadata, %{phase: phase, output_index: index})}
  end

  defp put_text_phase(chunk, _phase, _index), do: chunk

  defp maybe_add_tool_call_from_item(state, item) do
    item_type = item["type"] || item[:type]

    if is_binary(item_type) do
      case tool_usage_key_from_call_type(item_type) do
        nil ->
          state

        tool ->
          maybe_add_tool_call_id(state, tool, extract_tool_call_id(item, item_type))
      end
    else
      state
    end
  end

  defp tool_call_type_from_event(event_type) when is_binary(event_type) do
    case Regex.run(~r/^response\.([^.]+)\./, event_type) do
      [_, call_type] ->
        if String.ends_with?(call_type, "_call"), do: call_type

      _ ->
        nil
    end
  end

  # Client functions are executed by the caller, not supplier-hosted tools.
  @doc false
  def tool_usage_key_from_call_type("function_call"), do: nil

  def tool_usage_key_from_call_type(call_type) when is_binary(call_type) do
    if String.ends_with?(call_type, "_call") do
      base = String.replace_suffix(call_type, "_call", "")
      tool_usage_key(base)
    end
  end

  @doc false
  def tool_usage_key(base_type) when is_binary(base_type) do
    Map.get(@tool_usage_type_atoms, base_type, base_type)
  end

  defp extract_tool_call_id(data, call_type) when is_map(data) do
    call_type = if is_atom(call_type), do: Atom.to_string(call_type), else: call_type

    data["id"] || data[:id] || data["call_id"] || data[:call_id] ||
      data["item_id"] || data[:item_id] ||
      get_in(data, ["item", "id"]) ||
      get_in(data, [:item, :id]) ||
      extract_tool_call_id_from_payload(data, call_type)
  end

  defp extract_tool_call_id_from_payload(data, call_type) do
    call_data = Map.get(data, call_type) || maybe_get_call_atom_key(data, call_type)

    if is_map(call_data) do
      call_data["id"] || call_data[:id] || call_data["call_id"] || call_data[:call_id]
    end
  end

  defp maybe_get_call_atom_key(data, call_type) do
    atom_key = Map.get(@tool_call_atom_keys, call_type)

    if atom_key do
      Map.get(data, atom_key)
    end
  end

  defp maybe_add_tool_call_id(state, nil, _id), do: state
  defp maybe_add_tool_call_id(state, _tool, nil), do: state

  defp maybe_add_tool_call_id(state, tool, id) do
    tool_call_ids = Map.get(state, :tool_call_ids, %{})
    updated_ids = add_tool_call_id(tool_call_ids, tool, id)
    %{state | tool_call_ids: updated_ids}
  end

  defp add_tool_call_id(tool_call_ids, tool, id) when is_map(tool_call_ids) do
    ids = Map.get(tool_call_ids, tool, MapSet.new())

    updated_ids =
      if is_struct(ids, MapSet) do
        MapSet.put(ids, id)
      else
        MapSet.new([id])
      end

    Map.put(tool_call_ids, tool, updated_ids)
  end

  defp add_tool_call_id(tool_call_ids, _tool, _id), do: tool_call_ids

  @doc false
  def merge_tool_usage_into_chunks(chunks, state) do
    counts = tool_call_counts(state)

    {updated_chunks, usage_emitted?} =
      Enum.map_reduce(chunks, Map.get(state, :usage_emitted?, false), fn
        %ReqLLM.StreamChunk{type: :meta, metadata: meta} = chunk, emitted? ->
          {updated_meta, updated_emitted?} =
            maybe_merge_tool_usage(meta || %{}, counts, emitted?)

          {%{chunk | metadata: updated_meta}, updated_emitted?}

        chunk, emitted? ->
          {chunk, emitted?}
      end)

    {updated_chunks, %{state | usage_emitted?: usage_emitted?}}
  end

  defp tool_call_counts(state) do
    tool_call_ids = Map.get(state, :tool_call_ids, %{})

    Enum.reduce(tool_call_ids, %{}, fn {tool, ids}, acc ->
      count =
        if is_struct(ids, MapSet) do
          MapSet.size(ids)
        else
          0
        end

      if count > 0, do: Map.put(acc, tool, count), else: acc
    end)
  end

  defp maybe_merge_tool_usage(meta, counts, emitted?)
       when is_map(meta) and is_map(counts) and map_size(counts) > 0 do
    cond do
      Map.has_key?(meta, :usage) ->
        usage = Map.get(meta, :usage) || %{}
        updated_usage = merge_tool_usage_counts(usage, counts)
        {Map.put(meta, :usage, updated_usage), true}

      Map.get(meta, :terminal?) == true and not emitted? ->
        updated_usage = merge_tool_usage_counts(%{}, counts)
        {Map.put(meta, :usage, updated_usage), true}

      true ->
        {meta, emitted?}
    end
  end

  defp maybe_merge_tool_usage(meta, _counts, emitted?), do: {meta, emitted?}

  @doc false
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

  @doc false
  def stream_output_index(data) when is_map(data) do
    data["output_index"] || data[:output_index] || data["index"] || data[:index] || 0
  end
end

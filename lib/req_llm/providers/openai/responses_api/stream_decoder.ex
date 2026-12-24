defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.StreamDecoder do
  @moduledoc false

  alias ReqLLM.Providers.OpenAI.PersistentReasoning
  alias ReqLLM.Providers.OpenAI.ResponsesAPI
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ItemTypes
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ToolEncoder
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.Usage

  require ReqLLM.Debug, as: Debug

  @tool_call_atom_keys ItemTypes.tool_call_atom_keys()
  @tool_call_item_reserved_keys ["id", "call_id", "type", "status", :id, :call_id, :type, :status]
  @assistant_phases ItemTypes.assistant_phases()
  @text_delta_events ["response.output_text.delta", "response.refusal.delta"]
  @replayed_item_types ItemTypes.replayed_item_types()

  @spec decode_single_stream_event(term(), LLMDB.Model.t(), map() | nil) :: [
          ReqLLM.StreamChunk.t()
        ]
  def decode_single_stream_event(%{data: "[DONE]"}, _model, _state) do
    [ReqLLM.StreamChunk.meta(%{terminal?: true})]
  end

  def decode_single_stream_event(%{data: data} = event, model, state) when is_map(data) do
    event_type =
      Map.get(event, :event) || data["event"] || data["type"]

    Debug.dbug(
      fn ->
        "ResponsesAPI decode_stream_event: event=#{inspect(Map.keys(event))}, event_type=#{inspect(event_type)}"
      end,
      component: :provider
    )

    case event_type do
      type when type in @text_delta_events ->
        text = data["delta"] || ""
        if text == "", do: [], else: [ReqLLM.StreamChunk.text(text)]

      "response.reasoning.delta" ->
        text = data["delta"] || ""

        if text == "",
          do: [],
          else: [ReqLLM.StreamChunk.thinking(text, thinking_metadata(data, model.provider))]

      "response.reasoning_text.delta" ->
        text = data["delta"] || ""

        if text == "",
          do: [],
          else: [ReqLLM.StreamChunk.thinking(text, thinking_metadata(data, model.provider))]

      "response.reasoning_text.done" ->
        []

      "response.reasoning_summary_text.delta" ->
        text = data["delta"] || ""

        if text == "",
          do: [],
          else: [ReqLLM.StreamChunk.thinking(text, thinking_metadata(data, model.provider))]

      "response.reasoning_summary_text.done" ->
        []

      "response.reasoning_summary_part.added" ->
        reasoning_summary_part_chunk(data, :added)

      "response.reasoning_summary_part.done" ->
        reasoning_summary_part_chunk(data, :done)

      "response.usage" ->
        usage_data = Usage.response_usage(data)
        raw_usage = Usage.response_token_usage(usage_data)
        usage = Usage.normalize_responses_usage(raw_usage, data)

        [ReqLLM.StreamChunk.meta(%{usage: usage, model: model.id})]

      "response.output_text.done" ->
        []

      "response.output_text.annotation.added" ->
        case ReqLLM.Provider.Defaults.normalize_openai_annotations([data["annotation"]]) do
          [] -> []
          annotations -> [ReqLLM.StreamChunk.meta(%{annotations: annotations})]
        end

      _ ->
        decode_output_or_terminal_event(event_type, data, model, state)
    end
  end

  def decode_single_stream_event(_event, _model, _state), do: []

  defp decode_output_or_terminal_event("response.function_call.delta", data, _model, _state) do
    handle_function_call_delta(data)
  end

  defp decode_output_or_terminal_event(
         "response.function_call_arguments.delta",
         data,
         _model,
         _state
       ) do
    handle_function_call_arguments_delta(data)
  end

  defp decode_output_or_terminal_event(
         "response.function_call_arguments.done",
         data,
         _model,
         state
       ) do
    handle_function_call_arguments_done(data, state)
  end

  defp decode_output_or_terminal_event("response.function_call.name.delta", data, _model, _state) do
    handle_function_call_name_delta(data)
  end

  defp decode_output_or_terminal_event("response.output_item.added", data, _model, _state) do
    handle_output_item_added(data)
  end

  defp decode_output_or_terminal_event("response.output_item.done", data, model, state) do
    handle_output_item_done(data, state, model.provider)
  end

  defp decode_output_or_terminal_event("response.completed", data, model, state) do
    capture_completion_metadata(
      data,
      %{terminal?: true, finish_reason: :stop},
      model.provider,
      state
    )
  end

  defp decode_output_or_terminal_event("response.incomplete", data, model, state) do
    response = terminal_response(data)
    details = response["incomplete_details"]
    details = if is_map(details), do: details, else: %{}

    reason =
      details["reason"] ||
        data["reason"] ||
        "incomplete"

    capture_completion_metadata(
      data,
      %{
        terminal?: true,
        finish_reason: ResponseDecoder.normalize_finish_reason(reason)
      },
      model.provider,
      state
    )
  end

  defp decode_output_or_terminal_event("response.failed", data, model, state) do
    details = error_details(terminal_response(data))
    code = details["code"]
    message = details["message"] || code || "response failed"
    meta = %{terminal?: true, finish_reason: :error, error: message}
    meta = if code, do: Map.put(meta, :error_code, code), else: meta

    capture_completion_metadata(data, meta, model.provider, state)
  end

  # The Responses API nests the details under "error"
  # (`{"type":"error","error":{"code":...,"message":...}}`); older payloads put
  # them at the top level. Read both so a context overflow or rate limit is not
  # reported as a bare "stream error".
  defp decode_output_or_terminal_event("error", data, _model, _state) do
    details = error_details(data)
    code = data["code"] || details["code"]
    message = data["message"] || details["message"] || code || "stream error"

    meta = %{terminal?: true, finish_reason: :error, error: message}
    meta = if code, do: Map.put(meta, :error_code, code), else: meta

    [ReqLLM.StreamChunk.meta(meta)]
  end

  defp decode_output_or_terminal_event(_event_type, _data, _model, _state), do: []

  defp error_details(%{"error" => %{} = details}), do: details
  defp error_details(_data), do: %{}

  defp capture_completion_metadata(data, meta, provider, state) do
    response_data = terminal_response(data)
    usage_data = Usage.response_usage(response_data)
    response_id = response_data["id"]
    response_output = response_data["output"]
    response_output = if is_list(response_output), do: response_output, else: []

    meta =
      if response_id do
        Map.put(meta, :response_id, response_id)
      else
        meta
      end

    meta =
      if Map.has_key?(response_data, "usage") do
        raw_usage = Usage.response_token_usage(usage_data)
        usage = Usage.normalize_responses_usage(raw_usage, response_data)
        Map.put(meta, :usage, usage)
      else
        meta
      end

    meta =
      meta
      |> Map.merge(ResponseDecoder.extract_assistant_phase_metadata(response_output))
      |> ResponseDecoder.put_output_replay(
        response_output,
        provider,
        PersistentReasoning.replay?(response_data, state)
      )

    meta =
      maybe_put_reasoning_details(
        meta,
        ResponseDecoder.extract_reasoning_details_from_segments(response_output, provider)
      )

    meta = merge_code_interpreter_meta(meta, response_output)

    meta = merge_response_provider_meta(meta, response_data)

    meta = merge_annotations_meta(meta, response_output)

    meta = merge_refusals_meta(meta, response_output)

    [ReqLLM.StreamChunk.meta(meta)]
  end

  # A refusal completes with status "completed", so a `:stop` finish reason is
  # upgraded to `:content_filter` here, the way `ResponseBuilder` upgrades
  # `:stop` to `:tool_calls`.
  defp merge_refusals_meta(meta, response_output) do
    case ResponseDecoder.extract_refusals_from_segments(response_output) do
      [] ->
        meta

      refusals ->
        provider_meta = Map.get(meta, :provider_meta, %{})

        meta
        |> Map.put(:provider_meta, ResponseDecoder.put_refusals_meta(provider_meta, refusals))
        |> Map.replace_lazy(:finish_reason, &refusal_finish_reason/1)
    end
  end

  defp refusal_finish_reason(:stop), do: :content_filter
  defp refusal_finish_reason(finish_reason), do: finish_reason

  # The incremental `response.output_text.annotation.added` chunks are
  # event-only; the completed/incomplete response's full output is the
  # authoritative annotations list that lands in `provider_meta`.
  defp merge_annotations_meta(meta, response_output) when is_list(response_output) do
    case ResponseDecoder.extract_annotations_from_segments(response_output) do
      [] ->
        meta

      annotations ->
        provider_meta = Map.get(meta, :provider_meta, %{})

        Map.put(
          meta,
          :provider_meta,
          ResponseDecoder.put_annotations_meta(provider_meta, annotations)
        )
    end
  end

  defp maybe_put_reasoning_details(meta, []), do: meta

  defp maybe_put_reasoning_details(meta, details), do: Map.put(meta, :reasoning_details, details)

  # Mirrors the drop-list used by the non-streaming response builder (see
  # `decode_response_body/4` ~line 1546) so streaming and non-streaming
  # `provider_meta` capture the same set of OpenAI response fields
  # (service_tier, system_fingerprint, plus anything else OpenAI surfaces).
  @response_provider_meta_drop ["id", "model", "output_text", "output", "usage"]

  defp merge_response_provider_meta(meta, response) when is_map(response) do
    # `api_type` is stamped centrally by the OpenAI dispatcher
    # (`ReqLLM.Providers.OpenAI.decode_response/1`), so this path stays
    # focused on the response fields we pull out of stream `response.*`
    # events.
    extras =
      response
      |> Map.drop(@response_provider_meta_drop)
      |> drop_blanks()

    if map_size(extras) > 0 do
      case Map.get(meta, :provider_meta) do
        existing when is_map(existing) ->
          Map.put(meta, :provider_meta, Map.merge(existing, extras))

        _ ->
          Map.put(meta, :provider_meta, extras)
      end
    else
      meta
    end
  end

  defp merge_code_interpreter_meta(meta, response_output) when is_list(response_output) do
    items = ResponseDecoder.extract_code_interpreter_items(response_output)

    if items == [] do
      meta
    else
      provider_meta = Map.get(meta, :provider_meta, %{})
      updated = ResponseDecoder.put_code_interpreter_meta(provider_meta, items)
      Map.put(meta, :provider_meta, updated)
    end
  end

  defp drop_blanks(map) do
    map
    |> Enum.reject(fn {key, value} -> key != "service_tier" and value in [nil, ""] end)
    |> Map.new()
  end

  @spec ensure_stream_state(map() | nil) :: map()
  def ensure_stream_state(nil), do: ResponsesAPI.init_stream_state()

  def ensure_stream_state(state) when is_map(state) do
    state
    |> Map.put_new(:tool_call_ids, %{})
    |> Map.put_new(:usage_emitted?, false)
    |> Map.put_new(:emitted_tool_call_indexes, MapSet.new())
    |> Map.put_new(:argument_fragment_indexes, MapSet.new())
    |> Map.put_new(:text_delta_indexes, MapSet.new())
    |> Map.put_new(:message_phases, %{})
  end

  @spec track_emitted_tool_call_chunks(map(), [ReqLLM.StreamChunk.t()], term(), term()) :: map()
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

  def stream_event_type(%{data: data} = event) when is_map(data) do
    type = Map.get(event, :event) || data["event"] || data["type"]
    {type, data}
  end

  def stream_event_type(_event), do: {nil, nil}

  @spec track_tool_call(map(), term(), term()) :: map()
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
        tool = Usage.tool_usage_key_from_call_type(call_type)
        maybe_add_tool_call_id(state, tool, extract_tool_call_id(data, call_type))
    end
  end

  def track_tool_call(state, _event_type, _data), do: state

  @spec track_message_phase(map(), term(), term()) :: map()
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

  @spec stamp_text_phase([ReqLLM.StreamChunk.t()], term(), term(), map()) ::
          [ReqLLM.StreamChunk.t()]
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
      case Usage.tool_usage_key_from_call_type(item_type) do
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

  @spec merge_tool_usage_into_chunks([ReqLLM.StreamChunk.t()], map()) ::
          {[ReqLLM.StreamChunk.t()], map()}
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
        updated_usage = Usage.merge_tool_usage_counts(usage, counts)
        {Map.put(meta, :usage, updated_usage), true}

      Map.get(meta, :terminal?) == true and not emitted? ->
        updated_usage = Usage.merge_tool_usage_counts(%{}, counts)
        {Map.put(meta, :usage, updated_usage), true}

      true ->
        {meta, emitted?}
    end
  end

  defp maybe_merge_tool_usage(meta, _counts, emitted?), do: {meta, emitted?}

  defp handle_function_call_delta(%{"delta" => delta} = data) when is_map(delta) do
    # Use output_index to match the tool_call index from response.output_item.added
    index = data["output_index"] || data["index"] || 0
    call_id = data["call_id"] || data["id"] || "call_#{:erlang.unique_integer([:positive])}"

    chunks = []

    chunks =
      case delta["name"] do
        name when is_binary(name) and name != "" ->
          [
            ReqLLM.StreamChunk.tool_call(
              name,
              %{},
              Map.merge(
                %{
                  id: call_id,
                  index: index,
                  expects_arg_fragments: true
                },
                ReqLLM.Providers.OpenAI.Astra.async_metadata(delta)
              )
            )
          ]

        _ ->
          chunks
      end

    chunks =
      case delta["arguments"] do
        fragment when is_binary(fragment) and fragment != "" ->
          chunks ++
            [
              ReqLLM.StreamChunk.meta(%{
                tool_call_args: %{index: index, fragment: fragment}
              })
            ]

        _ ->
          chunks
      end

    chunks
  end

  defp handle_function_call_delta(_), do: []

  defp handle_function_call_arguments_delta(%{"delta" => fragment} = data)
       when is_binary(fragment) and fragment != "" do
    # Use output_index to match the tool_call index from response.output_item.added
    index = data["output_index"] || data["index"] || 0

    [
      ReqLLM.StreamChunk.meta(%{
        tool_call_args: %{index: index, fragment: fragment}
      })
    ]
  end

  defp handle_function_call_arguments_delta(_), do: []

  defp handle_function_call_arguments_done(data, state) do
    index = stream_output_index(data)

    if argument_fragment_emitted?(state, index) do
      []
    else
      arguments = data["arguments"] || data[:arguments] || data["delta"] || data[:delta]

      if is_binary(arguments) and arguments != "" do
        [
          ReqLLM.StreamChunk.meta(%{
            tool_call_args: %{index: index, fragment: arguments}
          })
        ]
      else
        []
      end
    end
  end

  defp handle_function_call_name_delta(%{"delta" => name} = data)
       when is_binary(name) and name != "" do
    # Use output_index to match the tool_call index from response.output_item.added
    index = data["output_index"] || data["index"] || 0
    call_id = data["call_id"] || data["id"] || "call_#{:erlang.unique_integer([:positive])}"

    [
      ReqLLM.StreamChunk.tool_call(name, %{}, %{
        id: call_id,
        index: index,
        expects_arg_fragments: true
      })
    ]
  end

  defp handle_function_call_name_delta(_), do: []

  defp handle_output_item_added(%{"item" => item} = data) when is_map(item) do
    handle_output_item_added_item(item, data)
  end

  defp handle_output_item_added(%{item: item} = data) when is_map(item) do
    handle_output_item_added_item(item, data)
  end

  defp handle_output_item_added(_), do: []

  defp handle_output_item_added_item(item, data) do
    case item["type"] || item[:type] do
      "function_call" ->
        index = stream_output_index(data)
        call_id = item["call_id"] || item[:call_id] || item["id"] || item[:id]
        call_id = call_id || "call_#{:erlang.unique_integer([:positive])}"
        name = item["name"] || item[:name]

        if name && name != "" do
          [
            ReqLLM.StreamChunk.tool_call(
              name,
              %{},
              Map.merge(
                %{
                  id: call_id,
                  index: index,
                  expects_arg_fragments: true
                },
                ToolEncoder.function_call_item_metadata(item)
              )
            )
          ]
        else
          []
        end

      type when is_binary(type) ->
        cond do
          ResponseDecoder.code_interpreter_item?(item) ->
            [ReqLLM.StreamChunk.meta(%{code_interpreter_item: item})]

          Map.has_key?(@tool_call_atom_keys, type) ->
            [
              ReqLLM.StreamChunk.meta(%{
                builtin_tool_started: %{
                  id: item["id"] || item[:id] || item["call_id"] || item[:call_id],
                  name: type,
                  index: stream_output_index(data),
                  started_at_unix_nano: System.system_time(:nanosecond)
                }
              })
            ]

          true ->
            []
        end

      _ ->
        []
    end
  end

  defp handle_output_item_done(%{"item" => item} = data, state, provider) when is_map(item) do
    handle_output_item_done_item(item, data, state, provider)
  end

  defp handle_output_item_done(%{item: item} = data, state, provider) when is_map(item) do
    handle_output_item_done_item(item, data, state, provider)
  end

  defp handle_output_item_done(_, _, _), do: []

  defp handle_output_item_done_item(item, data, state, provider) do
    type = item["type"] || item[:type]

    cond do
      type == "function_call" ->
        handle_function_call_item_done(item, data, state)

      type == "message" ->
        handle_message_item_done(item, data, state)

      type in @replayed_item_types ->
        [ResponseDecoder.provider_block_chunk(item, provider)]

      ResponseDecoder.code_interpreter_item?(item) ->
        [ReqLLM.StreamChunk.meta(%{code_interpreter_item: item})]

      is_binary(type) and Map.has_key?(@tool_call_atom_keys, type) ->
        handle_builtin_call_item_done(item, data, state, type)

      true ->
        []
    end
  end

  defp handle_builtin_call_item_done(item, data, state, type) do
    index = stream_output_index(data)
    status = ResponseDecoder.builtin_status_metadata(item)

    if tool_call_emitted?(state, index) do
      args =
        item
        |> Map.drop(@tool_call_item_reserved_keys)
        |> Jason.encode!()

      [
        ReqLLM.StreamChunk.meta(%{
          tool_call_args: %{index: index, fragment: args, builtin?: true}
        })
      ] ++
        if map_size(status) > 0 do
          [ReqLLM.StreamChunk.meta(%{tool_call_metadata: %{index: index, metadata: status}})]
        else
          []
        end
    else
      id = item["id"] || item[:id] || item["call_id"] || item[:call_id]

      args_map =
        item
        |> Map.drop(@tool_call_item_reserved_keys)

      [
        ReqLLM.StreamChunk.tool_call(
          type,
          args_map,
          Map.merge(status, %{
            id: id,
            index: index,
            builtin?: true,
            done_at_unix_nano: System.system_time(:nanosecond)
          })
        )
      ]
    end
  end

  defp handle_function_call_item_done(item, data, state) do
    index = stream_output_index(data)
    name = item["name"] || item[:name]
    call_id = item["call_id"] || item[:call_id] || item["id"] || item[:id]
    arguments = item["arguments"] || item[:arguments]

    chunks =
      if is_binary(name) and name != "" and not tool_call_emitted?(state, index) do
        [
          ReqLLM.StreamChunk.tool_call(
            name,
            %{},
            Map.merge(
              %{
                id: call_id,
                index: index,
                expects_arg_fragments: true
              },
              ToolEncoder.function_call_item_metadata(item)
            )
          )
        ]
      else
        []
      end

    metadata = ToolEncoder.function_call_item_metadata(item)

    chunks =
      if map_size(metadata) > 0 do
        chunks ++
          [ReqLLM.StreamChunk.meta(%{tool_call_metadata: %{index: index, metadata: metadata}})]
      else
        chunks
      end

    if is_binary(arguments) and arguments != "" and not argument_fragment_emitted?(state, index) do
      chunks ++
        [
          ReqLLM.StreamChunk.meta(%{
            tool_call_args: %{index: index, fragment: arguments}
          })
        ]
    else
      chunks
    end
  end

  defp handle_message_item_done(item, data, state) do
    index = stream_output_index(data)

    if text_delta_emitted?(state, index) do
      []
    else
      text = ResponseDecoder.message_item_text(item)

      if text == "",
        do: [],
        else: [ReqLLM.StreamChunk.text(text, item_phase_metadata(item, index))]
    end
  end

  defp item_phase_metadata(item, index) do
    case item["phase"] || item[:phase] do
      phase when phase in @assistant_phases -> %{phase: phase, output_index: index}
      _ -> %{}
    end
  end

  defp tool_call_emitted?(nil, _index), do: false

  defp tool_call_emitted?(state, index) do
    state
    |> Map.get(:emitted_tool_call_indexes, MapSet.new())
    |> MapSet.member?(index)
  end

  defp argument_fragment_emitted?(nil, _index), do: false

  defp argument_fragment_emitted?(state, index) do
    state
    |> Map.get(:argument_fragment_indexes, MapSet.new())
    |> MapSet.member?(index)
  end

  defp text_delta_emitted?(nil, _index), do: false

  defp text_delta_emitted?(state, index) do
    state
    |> Map.get(:text_delta_indexes, MapSet.new())
    |> MapSet.member?(index)
  end

  defp stream_output_index(data) when is_map(data) do
    data["output_index"] || data[:output_index] || data["index"] || data[:index] || 0
  end

  defp terminal_response(%{"response" => response}) when is_map(response), do: response
  defp terminal_response(_data), do: %{}

  defp thinking_metadata(data, provider) do
    item_id = data["item_id"] || data["id"]

    %{
      signature: data["encrypted_content"],
      encrypted?: data["encrypted_content"] != nil,
      provider: provider,
      format: "openai-responses-v1",
      provider_data: %{"type" => "reasoning", "id" => item_id}
    }
    |> maybe_put_present(:item_id, item_id)
    |> maybe_put_present(:output_index, data["output_index"])
    |> maybe_put_present(:summary_index, data["summary_index"])
  end

  defp maybe_put_present(map, _key, nil), do: map
  defp maybe_put_present(map, key, value), do: Map.put(map, key, value)

  defp reasoning_summary_part_chunk(data, status) do
    part = data["part"] || %{}

    [
      ReqLLM.StreamChunk.meta(%{
        reasoning_summary_part: %{
          status: status,
          item_id: data["item_id"],
          output_index: data["output_index"],
          summary_index: data["summary_index"],
          text: part["text"]
        }
      })
    ]
  end
end

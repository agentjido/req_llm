defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.StreamDecoder do
  @moduledoc false

  require ReqLLM.Debug, as: Debug

  import ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder,
    only: [
      builtin_status_metadata: 1,
      code_interpreter_item?: 1,
      extract_annotations_from_segments: 1,
      extract_assistant_phase_metadata: 1,
      extract_code_interpreter_items: 1,
      extract_reasoning_details_from_segments: 2,
      extract_refusals_from_segments: 1,
      function_call_item_metadata: 1,
      message_item_text: 1,
      provider_block_chunk: 2,
      put_annotations_meta: 2,
      put_code_interpreter_meta: 2,
      put_compaction_replay: 3,
      put_refusals_meta: 2
    ]

  import ReqLLM.Providers.OpenAI.ResponsesAPI.StreamState,
    only: [
      ensure_stream_state: 1,
      merge_tool_usage_into_chunks: 2,
      stamp_text_phase: 4,
      stream_event_type: 1,
      stream_output_index: 1,
      track_emitted_tool_call_chunks: 4,
      track_message_phase: 3,
      track_tool_call: 3
    ]

  import ReqLLM.Providers.OpenAI.ResponsesAPI.Usage,
    only: [
      normalize_responses_usage: 2,
      response_token_usage: 1,
      response_usage: 1,
      terminal_response: 1
    ]

  @tool_call_atom_keys %{
    "web_search_call" => :web_search_call,
    "web_search_preview_call" => :web_search_preview_call,
    "file_search_call" => :file_search_call,
    "mcp_call" => :mcp_call,
    "x_search_call" => :x_search_call
  }
  @tool_call_item_reserved_keys ["id", "call_id", "type", "status", :id, :call_id, :type, :status]
  @assistant_phases ["commentary", "final_answer"]
  @text_delta_events ["response.output_text.delta", "response.refusal.delta"]
  @tool_search_item_types ["tool_search_call", "tool_search_output"]
  @replayed_item_types ["compaction" | @tool_search_item_types]

  def decode_stream_event(event, model) do
    event
    |> decode_single_stream_event(model)
    |> ReqLLM.Providers.OpenAI.MultiAgent.stamp_chunks(
      if(is_map(event), do: Map.get(event, :data), else: nil)
    )
  end

  defp decode_single_stream_event(%{data: "[DONE]"}, _model) do
    [ReqLLM.StreamChunk.meta(%{terminal?: true})]
  end

  defp decode_single_stream_event(%{data: data} = event, model) when is_map(data) do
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
        usage_data = response_usage(data)
        raw_usage = response_token_usage(usage_data)
        usage = normalize_responses_usage(raw_usage, data)

        [ReqLLM.StreamChunk.meta(%{usage: usage, model: model.id})]

      "response.output_text.done" ->
        []

      "response.output_text.annotation.added" ->
        case ReqLLM.Provider.Defaults.normalize_openai_annotations([data["annotation"]]) do
          [] -> []
          annotations -> [ReqLLM.StreamChunk.meta(%{annotations: annotations})]
        end

      _ ->
        decode_output_or_terminal_event(event_type, data, model)
    end
  end

  defp decode_single_stream_event(_event, _model), do: []

  def decode_stream_event(event, model, state) do
    state = ensure_stream_state(state)
    {event_type, data} = stream_event_type(event)

    state =
      state
      |> track_tool_call(event_type, data)
      |> track_message_phase(event_type, data)

    chunks =
      event
      |> decode_stream_event_with_state(model, event_type, data, state)
      |> stamp_text_phase(event_type, data, state)
      |> ReqLLM.Providers.OpenAI.MultiAgent.stamp_chunks(data)

    state = track_emitted_tool_call_chunks(state, chunks, event_type, data)
    {updated_chunks, updated_state} = merge_tool_usage_into_chunks(chunks, state)
    {updated_chunks, updated_state}
  end

  defp decode_stream_event_with_state(_event, model, "response.output_item.done", data, state) do
    handle_output_item_done(data, state, model.provider)
  end

  defp decode_stream_event_with_state(
         _event,
         _model,
         "response.function_call_arguments.done",
         data,
         state
       ) do
    handle_function_call_arguments_done(data, state)
  end

  defp decode_stream_event_with_state(event, model, _event_type, _data, _state) do
    decode_stream_event(event, model)
  end

  defp decode_output_or_terminal_event("response.function_call.delta", data, _model) do
    handle_function_call_delta(data)
  end

  defp decode_output_or_terminal_event(
         "response.function_call_arguments.delta",
         data,
         _model
       ) do
    handle_function_call_arguments_delta(data)
  end

  defp decode_output_or_terminal_event(
         "response.function_call_arguments.done",
         data,
         _model
       ) do
    handle_function_call_arguments_done(data)
  end

  defp decode_output_or_terminal_event("response.function_call.name.delta", data, _model) do
    handle_function_call_name_delta(data)
  end

  defp decode_output_or_terminal_event("response.output_item.added", data, _model) do
    handle_output_item_added(data)
  end

  defp decode_output_or_terminal_event("response.output_item.done", data, model) do
    handle_output_item_done(data, nil, model.provider)
  end

  defp decode_output_or_terminal_event("response.completed", data, model) do
    capture_completion_metadata(
      data,
      %{terminal?: true, finish_reason: :stop},
      model.provider
    )
  end

  defp decode_output_or_terminal_event("response.incomplete", data, model) do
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
        finish_reason: ReqLLM.Provider.FinishReason.normalize(:openai_responses, reason)
      },
      model.provider
    )
  end

  defp decode_output_or_terminal_event("response.failed", data, model) do
    details = error_details(terminal_response(data))
    code = details["code"]
    message = details["message"] || code || "response failed"
    meta = %{terminal?: true, finish_reason: :error, error: message}
    meta = if code, do: Map.put(meta, :error_code, code), else: meta

    capture_completion_metadata(
      data,
      meta,
      model.provider
    )
  end

  # The Responses API nests the details under "error"
  # (`{"type":"error","error":{"code":...,"message":...}}`); older payloads put
  # them at the top level. Read both so a context overflow or rate limit is not
  # reported as a bare "stream error".
  defp decode_output_or_terminal_event("error", data, _model) do
    details = error_details(data)
    code = data["code"] || details["code"]
    message = data["message"] || details["message"] || code || "stream error"

    meta = %{terminal?: true, finish_reason: :error, error: message}
    meta = if code, do: Map.put(meta, :error_code, code), else: meta

    [ReqLLM.StreamChunk.meta(meta)]
  end

  defp decode_output_or_terminal_event(_event_type, _data, _model), do: []

  defp error_details(%{"error" => %{} = details}), do: details
  defp error_details(_data), do: %{}

  defp capture_completion_metadata(data, meta, provider) do
    response_data = terminal_response(data)
    usage_data = response_usage(response_data)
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
        raw_usage = response_token_usage(usage_data)
        usage = normalize_responses_usage(raw_usage, response_data)
        Map.put(meta, :usage, usage)
      else
        meta
      end

    meta =
      meta
      |> Map.merge(extract_assistant_phase_metadata(response_output))
      |> put_compaction_replay(response_output, provider)

    meta =
      maybe_put_reasoning_details(
        meta,
        extract_reasoning_details_from_segments(response_output, provider)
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
    case extract_refusals_from_segments(response_output) do
      [] ->
        meta

      refusals ->
        provider_meta = Map.get(meta, :provider_meta, %{})

        meta
        |> Map.put(:provider_meta, put_refusals_meta(provider_meta, refusals))
        |> Map.replace_lazy(:finish_reason, &refusal_finish_reason/1)
    end
  end

  defp refusal_finish_reason(:stop), do: :content_filter
  defp refusal_finish_reason(finish_reason), do: finish_reason

  # The incremental `response.output_text.annotation.added` chunks are
  # event-only; the completed/incomplete response's full output is the
  # authoritative annotations list that lands in `provider_meta`.
  defp merge_annotations_meta(meta, response_output) when is_list(response_output) do
    case extract_annotations_from_segments(response_output) do
      [] ->
        meta

      annotations ->
        provider_meta = Map.get(meta, :provider_meta, %{})
        Map.put(meta, :provider_meta, put_annotations_meta(provider_meta, annotations))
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
    items = extract_code_interpreter_items(response_output)

    if items == [] do
      meta
    else
      provider_meta = Map.get(meta, :provider_meta, %{})
      updated = put_code_interpreter_meta(provider_meta, items)
      Map.put(meta, :provider_meta, updated)
    end
  end

  defp drop_blanks(map) do
    map
    |> Enum.reject(fn {key, value} -> key != "service_tier" and value in [nil, ""] end)
    |> Map.new()
  end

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

  defp handle_function_call_arguments_done(data, state \\ nil)

  defp handle_function_call_arguments_done(%{} = data, state) do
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

  defp handle_function_call_arguments_done(_, _), do: []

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
                function_call_item_metadata(item)
              )
            )
          ]
        else
          []
        end

      type when is_binary(type) ->
        cond do
          code_interpreter_item?(item) ->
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
        [provider_block_chunk(item, provider)]

      code_interpreter_item?(item) ->
        [ReqLLM.StreamChunk.meta(%{code_interpreter_item: item})]

      is_binary(type) and Map.has_key?(@tool_call_atom_keys, type) ->
        handle_builtin_call_item_done(item, data, state, type)

      true ->
        []
    end
  end

  defp handle_builtin_call_item_done(item, data, state, type) do
    index = stream_output_index(data)
    status = builtin_status_metadata(item)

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
              function_call_item_metadata(item)
            )
          )
        ]
      else
        []
      end

    metadata = function_call_item_metadata(item)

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
      text = message_item_text(item)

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

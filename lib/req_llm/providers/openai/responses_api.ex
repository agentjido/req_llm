defmodule ReqLLM.Providers.OpenAI.ResponsesAPI do
  @moduledoc """
  OpenAI Responses API driver for Responses endpoint models.

  Implements the `ReqLLM.Providers.OpenAI.API` behaviour for OpenAI's Responses endpoint,
  which provides extended reasoning capabilities for advanced models.

  ## Endpoint

  `/v1/responses`

  ## Supported Models

  Models with `"api": "responses"` metadata:
  - o-series: o1, o3, o4, o1-preview, o1-mini
  - GPT-4.1 series: gpt-4.1, gpt-4.1-mini
  - GPT-5 series: gpt-5, gpt-5-preview

  ## Capabilities

  - **Reasoning**: Extended thinking with explicit reasoning token tracking when supported
  - **Streaming**: SSE-based streaming with reasoning deltas and usage events
  - **Tools**: Function calling with responses-specific format
  - **Reasoning effort**: Control computation intensity (minimal, low, medium, high)
  - **Enhanced usage**: Separate tracking of reasoning vs output tokens

  ## Encoding Specifics

  - Input messages use `input_text` content type instead of `text`
  - Token limits use `max_output_tokens` instead of `max_tokens`
  - Tool choice format: `{type: "function", name: "tool_name"}`
  - Reasoning effort: `{effort: "high"}` format
  - **Code Interpreter**: tool maps such as `%{"type" => "code_interpreter", "container" => ...}`
    are passed through unchanged to OpenAI. Both object containers
    (`%{"type" => "auto", ...}`) and string container IDs are supported.
    This is Responses-API-only; Chat Completions does not support the
    `code_interpreter` tool type.

  ## Code Interpreter

  Raw `code_interpreter_*` output items from the response are collected in
  `response.provider_meta["code_interpreter"]["items"]` and are excluded from
  normal text and function tool-call extraction.

  ## Decoding

  ### Non-streaming Responses

  Aggregates multiple output segment types:
  - `output_text` segments → text content
  - `reasoning` segments (summary + content) → thinking content
  - `function_call` segments → tool_call parts
  - `refusal` message parts → text content, `finish_reason: :content_filter`, and
    the refusal texts in `provider_meta["refusals"]` (see `ReqLLM.Response.refusals/1`)

  ### Streaming Events

  - `response.output_text.delta` → text chunks
  - `response.refusal.delta` → text chunks; `response.refusal.done` emits nothing
  - `response.reasoning.delta` / `response.reasoning_text.delta` → thinking chunks
  - `response.reasoning_summary_text.delta` → thinking chunks whose metadata carries
    `item_id`, `output_index` and `summary_index`
  - `response.reasoning_summary_part.added` / `.done` → meta chunks with a
    `reasoning_summary_part` map (`status`, `item_id`, `output_index`,
    `summary_index`, `text`) marking summary part boundaries
  - `response.output_item.done` with a `compaction` item → `:content_part` chunk
    holding a `:provider_block` that later requests replay verbatim
  - `response.usage` → usage metrics with reasoning_tokens
  - `response.completed` → terminal event with finish_reason, `:content_filter` when the
    output holds a refusal, whose texts are also put in `provider_meta["refusals"]`
  - `response.incomplete` → terminal event for truncated responses
  - `response.failed` → terminal event with `finish_reason: :error` and the failure message
  - `error` → terminal event with `finish_reason: :error` and the error message

  ## Usage Normalization

  Extracts reasoning tokens from `usage.output_tokens_details.reasoning_tokens` and provides:
  - `:reasoning_tokens` - Primary field (recommended)
  - `:reasoning` - Backward-compatibility alias (deprecated)
  """
  @behaviour ReqLLM.Providers.OpenAI.API

  alias ReqLLM.Providers.OpenAI.PersistentReasoning

  require Logger
  require ReqLLM.Debug, as: Debug

  @builtin_tool_types ~w(web_search web_search_preview file_search mcp x_search code_interpreter image_generation tool_search clock)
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
  @tool_call_item_reserved_keys ["id", "call_id", "type", "status", :id, :call_id, :type, :status]
  @assistant_phases ["commentary", "final_answer"]
  @text_delta_events ["response.output_text.delta", "response.refusal.delta"]
  @message_text_types ["output_text", "text", "refusal"]
  @reasoning_encrypted_content_include ["reasoning.encrypted_content"]
  @responses_item_providers [:openai, :openai_codex, :azure, :meta]
  @tool_search_item_types ["tool_search_call", "tool_search_output"]
  @timing_item_types ~w(reasoning_deadline current_time_reminder clock_call clock_call_output)
  @full_replay_item_types ["compaction" | @timing_item_types]
  @replayed_item_types @full_replay_item_types ++ @tool_search_item_types
  @summary_part_separator "\n\n"

  @impl true
  def path, do: "/responses"

  @doc "Path of the Responses API compaction endpoint."
  @spec compact_path() :: String.t()
  def compact_path, do: "/responses/compact"

  @impl true
  def encode_body(request) do
    body = build_body(request)
    encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()

    request
    |> ReqLLM.Providers.OpenAI.MultiAgent.put_http_header(body["model"])
    |> Map.put(:body, encoded)
  end

  def build_body(request) do
    context = request.options[:context] || %ReqLLM.Context{messages: []}
    model_name = request.options[:model] || request.options[:id]
    opts = request.options

    if opts[:operation] == :compact do
      build_compact_body(context, model_name, opts, request)
    else
      build_request_body(context, model_name, opts, request)
    end
  end

  @doc """
  Builds the request body for `POST /responses/compact`.

  Uses `previous_response_id` from `provider_options` when present; otherwise
  encodes the context into an `input` array, replaying reasoning and
  compaction items so the service can compact the full prior state.
  """
  @spec build_compact_body(ReqLLM.Context.t(), String.t(), map() | keyword(), map() | nil) ::
          map()
  def build_compact_body(context, model_name, opts, request \\ nil) do
    opts_map = if is_map(opts), do: opts, else: Map.new(opts)
    provider_opts = opts_map[:provider_options] || []

    ReqLLM.Providers.OpenAI.MultiAgent.configuration(
      Map.put(opts_map, :operation, :compact),
      model_name
    )

    case provider_opts[:previous_response_id] do
      id when is_binary(id) and id != "" ->
        %{"model" => model_name, "previous_response_id" => id}

      _ ->
        input = encode_input_items(context, model_name, request_provider(request), true)
        %{"model" => model_name, "input" => input}
    end
  end

  @impl true
  def decode_response({req, resp}) do
    case resp.status do
      200 ->
        decode_responses_success({req, resp})

      status ->
        err =
          ReqLLM.Error.API.Response.exception(
            reason: "OpenAI Responses API error",
            status: status,
            response_body: resp.body
          )

        {req, err}
    end
  end

  @impl true
  def decode_stream_event(event, model) do
    event
    |> decode_single_stream_event(model, nil)
    |> ReqLLM.Providers.OpenAI.MultiAgent.stamp_chunks(
      if(is_map(event), do: Map.get(event, :data), else: nil)
    )
  end

  defp decode_single_stream_event(%{data: "[DONE]"}, _model, _state) do
    [ReqLLM.StreamChunk.meta(%{terminal?: true})]
  end

  defp decode_single_stream_event(%{data: data} = event, model, state) when is_map(data) do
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
        decode_output_or_terminal_event(event_type, data, model, state)
    end
  end

  defp decode_single_stream_event(_event, _model, _state), do: []

  def decode_stream_event(event, model, state) do
    state = ensure_stream_state(state)
    {event_type, data} = stream_event_type(event)

    state =
      state
      |> track_tool_call(event_type, data)
      |> track_message_phase(event_type, data)

    chunks =
      event
      |> decode_single_stream_event(model, state)
      |> stamp_text_phase(event_type, data, state)
      |> ReqLLM.Providers.OpenAI.MultiAgent.stamp_chunks(data)

    state = track_emitted_tool_call_chunks(state, chunks, event_type, data)
    {updated_chunks, updated_state} = merge_tool_usage_into_chunks(chunks, state)
    {updated_chunks, updated_state}
  end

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
        finish_reason: normalize_finish_reason(reason)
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
      |> put_output_replay(
        response_output,
        provider,
        PersistentReasoning.replay?(response_data, state)
      )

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

  defp ensure_stream_state(nil), do: init_stream_state()

  defp ensure_stream_state(state) when is_map(state) do
    state
    |> Map.put_new(:tool_call_ids, %{})
    |> Map.put_new(:usage_emitted?, false)
    |> Map.put_new(:emitted_tool_call_indexes, MapSet.new())
    |> Map.put_new(:argument_fragment_indexes, MapSet.new())
    |> Map.put_new(:text_delta_indexes, MapSet.new())
    |> Map.put_new(:message_phases, %{})
  end

  defp track_emitted_tool_call_chunks(state, chunks, event_type, data) do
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

  defp stream_event_type(%{data: data} = event) when is_map(data) do
    type = Map.get(event, :event) || data["event"] || data["type"]
    {type, data}
  end

  defp stream_event_type(_event), do: {nil, nil}

  defp track_tool_call(state, "response.output_item.added", %{"item" => item})
       when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  defp track_tool_call(state, "response.output_item.added", %{item: item}) when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  defp track_tool_call(state, "response.output_item.done", %{"item" => item}) when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  defp track_tool_call(state, "response.output_item.done", %{item: item}) when is_map(item) do
    maybe_add_tool_call_from_item(state, item)
  end

  defp track_tool_call(state, event_type, data) when is_binary(event_type) and is_map(data) do
    case tool_call_type_from_event(event_type) do
      nil ->
        state

      call_type ->
        tool = tool_usage_key_from_call_type(call_type)
        maybe_add_tool_call_id(state, tool, extract_tool_call_id(data, call_type))
    end
  end

  defp track_tool_call(state, _event_type, _data), do: state

  defp track_message_phase(state, "response.output_item.added", data) when is_map(data) do
    item = data["item"] || data[:item]

    with %{} <- item,
         "message" <- item["type"] || item[:type],
         phase when phase in @assistant_phases <- item["phase"] || item[:phase] do
      %{state | message_phases: Map.put(state.message_phases, stream_output_index(data), phase)}
    else
      _ -> state
    end
  end

  defp track_message_phase(state, _event_type, _data), do: state

  defp stamp_text_phase(chunks, event_type, data, state)
       when event_type in @text_delta_events and is_map(data) do
    index = stream_output_index(data)

    case Map.fetch(state.message_phases, index) do
      {:ok, phase} -> Enum.map(chunks, &put_text_phase(&1, phase, index))
      :error -> chunks
    end
  end

  defp stamp_text_phase(chunks, _event_type, _data, _state), do: chunks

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
  defp tool_usage_key_from_call_type("function_call"), do: nil

  defp tool_usage_key_from_call_type(call_type) when is_binary(call_type) do
    if String.ends_with?(call_type, "_call") do
      base = String.replace_suffix(call_type, "_call", "")
      tool_usage_key(base)
    end
  end

  defp tool_usage_key(base_type) when is_binary(base_type) do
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

  defp merge_tool_usage_into_chunks(chunks, state) do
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

  defp merge_tool_usage_counts(usage, counts) when is_map(usage) and is_map(counts) do
    Enum.reduce(counts, usage, fn {tool, count}, acc ->
      merge_tool_usage_count(acc, tool, count)
    end)
  end

  defp merge_tool_usage_counts(usage, _counts), do: usage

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

  # ========================================================================
  # Shared Request Building Helpers (used by both encode_body and attach_stream)
  # ========================================================================

  defp build_request_headers(model, opts) do
    ReqLLM.Providers.OpenAI.auth_header_list(
      ReqLLM.Providers.OpenAI.resolve_request_credential!(model, opts)
    ) ++
      [{"Content-Type", "application/json"}] ++
      ReqLLM.Providers.OpenAI.MultiAgent.headers(opts, model.provider_model_id || model.id)
  end

  defp build_request_url(opts) do
    case Keyword.get(opts, :base_url) do
      nil -> ReqLLM.Providers.OpenAI.base_url() <> path()
      base_url -> "#{base_url}#{path()}"
    end
  end

  @doc false
  def build_request_body(context, model_name, opts, request) do
    build_request_body(context, model_name, opts, request, request_provider(request))
  end

  @doc false
  def build_request_body(context, model_name, opts, request, target_provider) do
    opts_map = if is_map(opts), do: opts, else: Map.new(opts)
    model = request_model(request) || opts_map[:req_llm_model] || %{id: model_name}
    ReqLLM.Providers.OpenAI.Astra.validate_options!(model, Map.to_list(opts_map))
    provider_opts = opts_map[:provider_options] || []

    store = Keyword.get(provider_opts, :store, default_store(model_name))

    previous_response_id = previous_response_id(store, opts_map, provider_opts, context)

    replay_output_items? = previous_response_id == nil

    input = encode_input_items(context, model_name, target_provider, replay_output_items?)

    # Only append explicit provider-supplied tool_outputs (e.g. for manual overrides).
    # Context-based tool outputs are now encoded inline above.
    input =
      case provider_opts[:tool_outputs] do
        outputs when is_list(outputs) and outputs != [] ->
          input ++ encode_tool_outputs(outputs)

        _ ->
          input
      end

    max_output_tokens =
      opts_map[:max_output_tokens] ||
        opts_map[:max_completion_tokens] ||
        opts_map[:max_tokens]

    temp_request = request || %{options: opts_map}

    tools = encode_tools_if_any(temp_request) |> ensure_deep_research_tools(temp_request)

    tool_choice = encode_tool_choice(opts_map[:tool_choice])
    reasoning = encode_reasoning(reasoning_input(opts_map, provider_opts))
    service_tier = opts_map[:service_tier] || provider_opts[:service_tier]
    persistent = PersistentReasoning.enabled?(opts_map)
    include = response_include(provider_opts, model_name, persistent)

    text_format = encode_text_format(provider_opts[:response_format], provider_opts[:verbosity])

    body =
      Map.new()
      |> Map.put("model", model_name)
      |> Map.put("input", input)
      |> maybe_put_string("stream", opts_map[:stream])
      |> maybe_put_string("max_output_tokens", max_output_tokens)
      |> maybe_put_string("reasoning", reasoning)
      |> put_nonreasoning_sampling(model_name, opts_map)
      |> maybe_put_string("tools", tools)
      |> PersistentReasoning.put_mode(persistent)
      |> maybe_put_string("tool_choice", tool_choice)
      |> maybe_put_string("parallel_tool_calls", opts_map[:parallel_tool_calls])
      |> maybe_put_string("service_tier", service_tier)
      |> maybe_put_string("max_tool_calls", provider_opts[:openai_max_tool_calls])
      |> maybe_put_string(
        "multi_agent",
        ReqLLM.Providers.OpenAI.MultiAgent.configuration(opts_map, model_name)
      )
      |> maybe_put_string("prompt_cache_key", provider_opts[:prompt_cache_key])
      |> maybe_put_string("prompt_cache_options", provider_opts[:prompt_cache_options])
      |> maybe_put_string("access_programs", access_programs!(opts_map, provider_opts))
      |> maybe_put_string("include", include)
      |> maybe_put_string("text", text_format)
      |> maybe_put_string(
        "context_management",
        encode_context_management(provider_opts[:context_management])
      )

    body =
      if previous_response_id do
        body
        |> Map.put("previous_response_id", previous_response_id)
        |> maybe_put_store_true(store)
      else
        body
      end

    if store == false do
      Map.put(body, "store", false)
    else
      body
    end
  end

  defp put_nonreasoning_sampling(body, model_name, opts) do
    if ReqLLM.Providers.OpenAI.AdapterHelpers.gpt6_model?(model_name) and
         not ReqLLM.Providers.OpenAI.AdapterHelpers.required_reasoning_model?(model_name) and
         get_in(body, ["reasoning", "effort"]) == "none" do
      body
      |> maybe_put_string("temperature", opts[:temperature])
      |> maybe_put_string("top_p", opts[:top_p])
    else
      body
    end
  end

  @doc false
  def encode_input_items(context, model_name, target_provider, replay_output_items?) do
    context.messages
    |> Enum.reduce([], fn msg, input_acc ->
      encode_input_message(msg, input_acc, model_name, target_provider, replay_output_items?)
    end)
    |> Enum.reverse()
  end

  defp encode_input_message(
         %ReqLLM.Message{
           metadata: %{responses_replay: %{provider: provider, items: items}}
         },
         input_acc,
         _model_name,
         provider,
         true
       )
       when is_list(items) and provider in @responses_item_providers do
    push_input_items(input_acc, items)
  end

  defp encode_input_message(
         %ReqLLM.Message{role: :tool, tool_call_id: tool_call_id} = msg,
         input_acc,
         _model_name,
         _target_provider,
         _replay?
       )
       when is_binary(tool_call_id) do
    [encode_tool_message_inline(msg) | input_acc]
  end

  defp encode_input_message(%ReqLLM.Message{role: :tool}, input_acc, _, _, _), do: input_acc

  defp encode_input_message(
         %ReqLLM.Message{role: :assistant} = msg,
         input_acc,
         _model_name,
         target_provider,
         replay_output_items?
       ) do
    {content_items, reasoning} =
      if replay_output_items? do
        {encode_ordered_assistant_items(msg, target_provider),
         encode_reasoning_details_from_message(msg, target_provider)}
      else
        {encode_assistant_message_items(msg), []}
      end

    {leading_blocks, remaining_items} =
      Enum.split_while(content_items, &(&1["type"] == "compaction"))

    input_acc
    |> push_input_items(leading_blocks)
    |> push_input_items(reasoning)
    |> push_input_items(remaining_items)
    |> push_input_items(encode_tool_calls_as_function_calls(msg.tool_calls || []))
  end

  defp encode_input_message(%ReqLLM.Message{} = msg, input_acc, model_name, _target, _replay?) do
    content = Enum.flat_map(msg.content, &encode_input_content_part(&1, "input_text"))

    if content == [] do
      input_acc
    else
      updates = ReqLLM.Providers.OpenAI.Astra.configuration_items(msg, model_name)
      encoded = %{"role" => Atom.to_string(msg.role), "content" => content}
      [encoded | push_input_items(input_acc, updates)]
    end
  end

  defp encode_ordered_assistant_items(msg, target_provider) do
    if Enum.any?(msg.content, &replayed_item_part?/1) do
      msg.content
      |> Enum.chunk_by(&replayed_item_part?/1)
      |> Enum.flat_map(fn [first | _] = parts ->
        if replayed_item_part?(first) do
          Enum.flat_map(parts, fn part ->
            if replayable_provider_block?(part.metadata, target_provider),
              do: [part.data],
              else: []
          end)
        else
          encode_assistant_message_items(%{
            msg
            | content: parts,
              metadata: Map.delete(msg.metadata, :phase_items)
          })
        end
      end)
    else
      encode_assistant_message_items(msg)
    end
  end

  defp replayable_provider_block?(metadata, target_provider) do
    provider = Map.get(metadata, :provider) || Map.get(metadata, "provider")
    block_type = Map.get(metadata, :block_type) || Map.get(metadata, "block_type")
    provider == target_provider and block_type in @replayed_item_types
  end

  defp replayed_item_part?(%ReqLLM.Message.ContentPart{type: :provider_block, metadata: metadata}) do
    block_type = Map.get(metadata, :block_type) || Map.get(metadata, "block_type")
    block_type in @replayed_item_types
  end

  defp replayed_item_part?(_part), do: false

  defp push_input_items(reversed_input, items) do
    Enum.reverse(items, reversed_input)
  end

  defp include_previous_response_id?(false, %{responses_transport: :websocket}), do: true
  defp include_previous_response_id?(false, _opts), do: false
  defp include_previous_response_id?(_store, _opts), do: true

  defp previous_response_id(false, %{responses_transport: :background}, provider_opts, _context),
    do: provider_opts[:previous_response_id]

  defp previous_response_id(store, opts, provider_opts, context) do
    if include_previous_response_id?(store, opts) do
      provider_opts[:previous_response_id] || extract_previous_response_id_from_context(context)
    end
  end

  defp maybe_put_store_true(body, false), do: body
  defp maybe_put_store_true(body, _store), do: Map.put(body, "store", true)

  defp default_store(model_name) do
    !ReqLLM.Providers.OpenAI.AdapterHelpers.codex_model?(model_name)
  end

  defp response_include(provider_opts, _model_name, true) do
    Enum.uniq(Keyword.get(provider_opts, :include, []) ++ @reasoning_encrypted_content_include)
  end

  defp response_include(provider_opts, model_name, _persistent) do
    cond do
      Keyword.has_key?(provider_opts, :include) ->
        provider_opts[:include]

      ReqLLM.Providers.OpenAI.AdapterHelpers.reasoning_model?(model_name) ->
        @reasoning_encrypted_content_include

      true ->
        nil
    end
  end

  defp encode_tool_message_inline(%ReqLLM.Message{role: :tool} = msg) do
    if has_image_content?(msg.content) do
      output_parts =
        Enum.flat_map(msg.content, fn part ->
          encode_input_content_part(part, "input_text")
        end)

      %{
        "type" => "function_call_output",
        "call_id" => msg.tool_call_id,
        "output" => output_parts
      }
    else
      output =
        if ReqLLM.ToolResult.explicit_content?(msg) do
          extract_tool_output_text(msg.content)
        else
          case ReqLLM.ToolResult.output_from_message(msg) do
            nil -> extract_tool_output_text(msg.content)
            value -> value
          end
        end

      output_string =
        cond do
          is_binary(output) -> output
          is_map(output) or is_list(output) -> Jason.encode!(output)
          true -> to_string(output)
        end

      %{
        "type" => "function_call_output",
        "call_id" => msg.tool_call_id,
        "output" => output_string
      }
    end
  end

  defp encode_assistant_message_items(%ReqLLM.Message{} = msg) do
    phase_items = encode_phase_items_from_metadata(msg.metadata)

    cond do
      phase_items != [] ->
        phase_items

      Enum.any?(msg.content, &phased_text_part?/1) ->
        encode_phased_content_parts(msg.content)

      true ->
        content =
          Enum.flat_map(msg.content, fn part ->
            encode_input_content_part(part, "output_text")
          end)

        if content == [] do
          []
        else
          [
            %{"role" => "assistant", "content" => content}
            |> maybe_put_assistant_phase(msg.metadata)
          ]
        end
    end
  end

  defp phased_text_part?(%ReqLLM.Message.ContentPart{type: :text, metadata: %{phase: phase}}),
    do: valid_assistant_phase?(phase)

  defp phased_text_part?(_part), do: false

  defp encode_phased_content_parts(parts) do
    parts
    |> Enum.flat_map(fn part ->
      case encode_input_content_part(part, "output_text") do
        [] -> []
        blocks -> [{content_part_phase(part), blocks}]
      end
    end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{phase, _blocks} | _] = group ->
      %{"role" => "assistant", "content" => Enum.flat_map(group, &elem(&1, 1))}
      |> maybe_put_string("phase", phase)
    end)
  end

  defp content_part_phase(part) do
    if phased_text_part?(part), do: part.metadata.phase, else: nil
  end

  defp encode_phase_items_from_metadata(%{phase_items: items}) when is_list(items) do
    items
    |> Enum.flat_map(fn item ->
      phase = item["phase"]
      content = normalize_phase_item_content(item["content"])

      if valid_assistant_phase?(phase) and content != [] do
        [%{"role" => "assistant", "phase" => phase, "content" => content}]
      else
        []
      end
    end)
  end

  defp encode_phase_items_from_metadata(_), do: []

  defp maybe_put_assistant_phase(item, %{phase: phase}) when is_binary(phase) do
    if valid_assistant_phase?(phase) do
      Map.put(item, "phase", phase)
    else
      item
    end
  end

  defp maybe_put_assistant_phase(item, _), do: item

  defp has_image_content?(content) when is_list(content) do
    Enum.any?(content, fn
      %ReqLLM.Message.ContentPart{type: :image} -> true
      %ReqLLM.Message.ContentPart{type: :image_url} -> true
      %ReqLLM.Message.ContentPart{type: :file} -> true
      _ -> false
    end)
  end

  defp has_image_content?(_), do: false

  defp encode_input_content_part(
         %ReqLLM.Message.ContentPart{type: :text, text: text, metadata: metadata},
         type
       ) do
    block =
      %{"type" => type, "text" => text}
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [block]
  end

  defp encode_input_content_part(
         %ReqLLM.Message.ContentPart{
           type: :image,
           data: data,
           media_type: media_type,
           metadata: metadata
         },
         _type
       ) do
    base64 = Base.encode64(data)

    block =
      %{"type" => "input_image", "image_url" => "data:#{media_type};base64,#{base64}"}
      |> maybe_put_image_detail(metadata)
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [block]
  end

  defp encode_input_content_part(
         %ReqLLM.Message.ContentPart{type: :image_url, url: url, metadata: metadata},
         _type
       ) do
    block =
      %{"type" => "input_image", "image_url" => url}
      |> maybe_put_image_detail(metadata)
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [block]
  end

  defp encode_input_content_part(
         %ReqLLM.Message.ContentPart{
           type: :file,
           file_id: legacy_file_id,
           filename: filename,
           metadata: metadata
         } = part,
         _type
       )
       when is_binary(legacy_file_id) and legacy_file_id != "" do
    file_id = provider_file_id(part, :openai, legacy_file_id)

    file =
      %{"type" => "input_file", "file_id" => file_id}
      |> maybe_put_string("filename", filename)
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [file]
  end

  defp encode_input_content_part(
         %ReqLLM.Message.ContentPart{
           type: :file,
           data: data,
           media_type: media_type,
           filename: filename,
           metadata: metadata
         },
         _type
       )
       when is_binary(data) do
    base64 = Base.encode64(data)

    file =
      %{"type" => "input_file", "file_data" => "data:#{media_type};base64,#{base64}"}
      |> maybe_put_string("filename", filename)
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [file]
  end

  defp encode_input_content_part(_, _type), do: []

  @prompt_cache_block_types ~w(input_text input_image input_file)

  defp maybe_put_prompt_cache_breakpoint(%{"type" => type} = block, metadata)
       when type in @prompt_cache_block_types and is_map(metadata) do
    breakpoint =
      Map.get(metadata, :prompt_cache_breakpoint) ||
        Map.get(metadata, "prompt_cache_breakpoint")

    maybe_put_string(block, "prompt_cache_breakpoint", breakpoint)
  end

  defp maybe_put_prompt_cache_breakpoint(block, _metadata), do: block

  defp maybe_put_image_detail(block, %{detail: detail}) when not is_nil(detail),
    do: Map.put(block, "detail", to_string(detail))

  defp maybe_put_image_detail(block, %{"detail" => detail}) when not is_nil(detail),
    do: Map.put(block, "detail", to_string(detail))

  defp maybe_put_image_detail(block, _metadata), do: block

  defp provider_file_id(part, provider, legacy_file_id) do
    case ReqLLM.ProviderFileReference.reference_id(part, provider) do
      {:ok, reference_id} -> reference_id
      :error -> legacy_file_id
    end
  end

  defp encode_reasoning_details_from_message(
         %ReqLLM.Message{reasoning_details: nil},
         _target_provider
       ),
       do: []

  defp encode_reasoning_details_from_message(
         %ReqLLM.Message{reasoning_details: []},
         _target_provider
       ),
       do: []

  defp encode_reasoning_details_from_message(
         %ReqLLM.Message{reasoning_details: details},
         target_provider
       ) do
    details
    |> Enum.sort_by(& &1.index)
    |> Enum.flat_map(&encode_single_reasoning_detail(&1, target_provider))
  end

  defp encode_single_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: provider} = detail,
         target_provider
       )
       when provider == target_provider and provider in @responses_item_providers do
    encode_responses_reasoning_detail(detail)
  end

  defp encode_single_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: provider},
         target_provider
       ) do
    Logger.debug(
      "Skipping reasoning detail from provider #{inspect(provider)} for #{inspect(target_provider)} request"
    )

    []
  end

  defp encode_single_reasoning_detail(_, _target_provider), do: []

  defp encode_responses_reasoning_detail(detail) do
    item = %{"type" => "reasoning"}

    item =
      if detail.provider_data["id"] do
        Map.put(item, "id", detail.provider_data["id"])
      else
        item
      end

    item =
      if detail.signature do
        Map.put(item, "encrypted_content", detail.signature)
      else
        item
      end

    [Map.put(item, "summary", reasoning_summary_items(detail))]
  end

  defp reasoning_summary_items(%ReqLLM.Message.ReasoningDetails{
         provider_data: %{"summary" => parts}
       })
       when is_list(parts),
       do: parts

  defp reasoning_summary_items(%ReqLLM.Message.ReasoningDetails{text: text}) when is_binary(text),
    do: [%{"type" => "summary_text", "text" => text}]

  defp reasoning_summary_items(_detail), do: []

  defp maybe_put_summary_parts(provider_data, parts) when is_list(parts) and parts != [],
    do: Map.put(provider_data, "summary", parts)

  defp maybe_put_summary_parts(provider_data, _parts), do: provider_data

  # ========================================================================

  @impl true
  def attach_stream(model, context, opts, _finch_name) do
    base_headers = build_request_headers(model, opts) ++ [{"Accept", "text/event-stream"}]
    custom_headers = ReqLLM.Provider.Utils.extract_custom_headers(opts[:req_http_options])
    headers = base_headers ++ custom_headers

    base_url = ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, opts)

    cleaned_opts =
      opts
      |> Keyword.delete(:finch_name)
      |> Keyword.delete(:compiled_schema)
      |> Keyword.put(:provider_options, Keyword.get(opts, :provider_options, []))
      |> Keyword.put(:stream, true)
      |> Keyword.put(:model, model.provider_model_id || model.id)
      |> Keyword.put(:context, context)
      |> Keyword.put(:base_url, base_url)
      |> Keyword.put(:req_llm_model, model)

    body = build_request_body(context, model.provider_model_id || model.id, cleaned_opts, nil)
    url = build_request_url(cleaned_opts)

    encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()
    {:ok, Finch.build(:post, url, headers, encoded)}
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Responses API streaming request: #{Exception.message(error)}"
       )}
  end

  @impl true
  def attach_websocket_stream(model, context, opts) do
    headers = ReqLLM.Providers.OpenAI.WebSocket.headers(model, opts)
    url = ReqLLM.Providers.OpenAI.WebSocket.responses_url(model, opts)

    cleaned_opts =
      opts
      |> Keyword.delete(:finch_name)
      |> Keyword.delete(:compiled_schema)
      |> Keyword.put(:provider_options, Keyword.get(opts, :provider_options, []))
      |> Keyword.put(:stream, nil)
      |> Keyword.put(:responses_transport, :websocket)
      |> Keyword.put(:model, model.provider_model_id || model.id)
      |> Keyword.put(:context, context)
      |> Keyword.put(
        :base_url,
        ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, opts)
      )
      |> Keyword.put(:req_llm_model, model)

    body = build_request_body(context, model.provider_model_id || model.id, cleaned_opts, nil)
    create_event = Map.put(body, "type", "response.create")

    {:ok,
     %{
       url: url,
       headers: headers,
       initial_messages: [Jason.encode!(create_event)],
       http_context: ReqLLM.Providers.OpenAI.WebSocket.http_context(url, headers),
       canonical_json: body,
       fallback_transport: :http
     }}
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Responses API websocket request: #{Exception.message(error)}"
       )}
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

  defp provider_block_chunk(item, provider) do
    ReqLLM.StreamChunk.content_part(
      ReqLLM.Message.ContentPart.provider_block(provider, stringify_keys(item))
    )
  end

  defp put_output_replay(metadata, [], _provider, _persistent), do: metadata

  defp put_output_replay(metadata, segments, provider, persistent) do
    if persistent or Enum.any?(segments, &(&1["type"] in @full_replay_item_types)) or
         ReqLLM.Providers.OpenAI.MultiAgent.attributed?(segments) do
      Map.put(metadata, :responses_replay, %{provider: provider, items: segments})
    else
      metadata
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

  defp message_item_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.filter(&(&1["type"] in @message_text_types))
    |> Enum.map_join("", &extract_text_field/1)
  end

  defp message_item_text(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&((Map.get(&1, :type) || Map.get(&1, "type")) in @message_text_types))
    |> Enum.map_join("", &extract_text_field/1)
  end

  defp message_item_text(_), do: ""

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

  defp maybe_put_string(map, _key, nil), do: map
  defp maybe_put_string(map, key, value), do: Map.put(map, key, value)

  defp access_programs!(opts, provider_opts) do
    selection =
      case Keyword.fetch(provider_opts, :access_programs) do
        :error -> Map.fetch(opts, :access_programs)
        value -> value
      end

    with {:ok, programs} <- selection,
         {:ok, normalized_programs} <- ReqLLM.Providers.OpenAI.validate_access_programs(programs) do
      normalized_programs
    else
      :error ->
        nil

      {:error, message} ->
        raise ReqLLM.Error.Invalid.Parameter,
          parameter: "invalid access_programs value, #{message}"
    end
  end

  # Extract the most recent response_id from assistant messages.
  # This should be the LAST assistant message, not specifically one with tool_calls.
  # The response_id creates a chain: A -> B -> C, and we need to continue from the
  # most recent response in the chain.
  defp extract_previous_response_id_from_context(context) do
    context.messages
    |> Enum.reverse()
    |> Enum.find_value(fn msg ->
      case msg do
        %{role: :assistant, metadata: %{response_id: id}} when is_binary(id) ->
          id

        _ ->
          nil
      end
    end)
  end

  # NOTE: find_pending_tool_call_ids/1 and extract_tool_outputs_from_messages/1
  # were removed. Tool outputs are now encoded inline in build_request_body/4
  # during the message reduce, ensuring every function_call in the input array
  # has a matching function_call_output. The previous approach only included
  # outputs from the most recent tool round, causing "No tool output found"
  # errors on multi-turn tool calling.

  defp extract_tool_output_text(content_parts) do
    content_parts
    |> Enum.find_value(fn part ->
      if part.type == :text, do: part.text
    end)
    |> case do
      nil -> ""
      text -> text
    end
  end

  defp encode_tool_outputs(outputs) when is_list(outputs) do
    Enum.map(outputs, fn output ->
      call_id = output[:call_id]
      raw_output = output[:output]

      output_string =
        cond do
          is_binary(raw_output) -> raw_output
          is_map(raw_output) or is_list(raw_output) -> Jason.encode!(raw_output)
          true -> to_string(raw_output)
        end

      %{
        "type" => "function_call_output",
        "call_id" => call_id,
        "output" => output_string
      }
    end)
  end

  defp encode_tool_calls_as_function_calls(tool_calls) do
    tool_calls
    |> Enum.reject(&ReqLLM.ToolCall.builtin?/1)
    |> Enum.map(fn tc ->
      %{
        "type" => "function_call",
        "call_id" => tc.id,
        "name" => ReqLLM.ToolCall.name(tc),
        "arguments" => ReqLLM.ToolCall.args_json(tc)
      }
      |> ReqLLM.Providers.OpenAI.Astra.put_async(ReqLLM.ToolCall.metadata(tc))
      |> put_namespace(ReqLLM.ToolCall.metadata(tc))
    end)
  end

  # A call to a function that tool search loaded carries the namespace it was
  # loaded under: the namespace's name, or the function's own name when it has
  # none. Once the search items are replayed, the API rejects the call unless
  # the namespace comes back with it.
  defp namespace_metadata(item) do
    case item["namespace"] || item[:namespace] do
      namespace when is_binary(namespace) and namespace != "" -> %{namespace: namespace}
      _ -> %{}
    end
  end

  defp put_namespace(item, metadata) do
    case Map.get(metadata, :namespace) || Map.get(metadata, "namespace") do
      namespace when is_binary(namespace) and namespace != "" ->
        Map.put(item, "namespace", namespace)

      _ ->
        item
    end
  end

  defp function_call_item_metadata(item) do
    item
    |> ReqLLM.Providers.OpenAI.Astra.async_metadata()
    |> Map.merge(namespace_metadata(item))
  end

  defp encode_tools_if_any(request) do
    case request.options[:tools] do
      nil -> nil
      [] -> nil
      tools -> encode_tools_for_responses_api(tools)
    end
  end

  # Functions that share an OpenAI `namespace` provider option are sent as one
  # `namespace` tool, in the position of the first of them. Every other tool
  # keeps its place, so the tool list is identical on every request.
  defp encode_tools_for_responses_api(tools) do
    {entries, namespaces} =
      Enum.reduce(tools, {[], %{}}, fn tool, {entries, namespaces} ->
        encoded = encode_tool_for_responses_api(tool)

        case tool_namespace(tool) do
          nil ->
            {[{:tool, encoded} | entries], namespaces}

          {name, description} ->
            case Map.fetch(namespaces, name) do
              {:ok, {group_description, group_tools}} ->
                {entries,
                 Map.put(
                   namespaces,
                   name,
                   {group_description || description, [encoded | group_tools]}
                 )}

              :error ->
                {[{:namespace, name} | entries],
                 Map.put(namespaces, name, {description, [encoded]})}
            end
        end
      end)

    entries
    |> Enum.reverse()
    |> Enum.map(fn
      {:tool, encoded} -> encoded
      {:namespace, name} -> encode_namespace_tool(name, Map.fetch!(namespaces, name))
    end)
  end

  defp tool_namespace(%ReqLLM.Tool{} = tool) do
    options = ReqLLM.Tool.provider_options(tool, :openai)

    case option_value(options, :namespace) do
      name when is_binary(name) and name != "" ->
        {name, non_blank(option_value(options, :namespace_description))}

      _ ->
        nil
    end
  end

  defp tool_namespace(_tool), do: nil

  defp option_value(options, key),
    do: Map.get(options, key) || Map.get(options, Atom.to_string(key))

  defp non_blank(value) when is_binary(value) and value != "", do: value
  defp non_blank(_value), do: nil

  # The API requires a description on every namespace. Without a
  # `namespace_description` option, the namespace's name stands in.
  defp encode_namespace_tool(name, {description, tools}) do
    %{
      "type" => "namespace",
      "name" => name,
      "description" => description || "Tools for #{name}.",
      "tools" => Enum.reverse(tools)
    }
  end

  defp ensure_deep_research_tools(tools, request) do
    case request_model(request) || lookup_request_model(request) do
      %LLMDB.Model{} = model ->
        maybe_ensure_deep_research_tools(tools, model)

      _ ->
        tools
    end
  end

  defp request_model(%Req.Request{} = request) do
    Req.Request.get_private(request, :req_llm_model) || request.options[:req_llm_model]
  end

  defp request_model(%{options: options}) do
    options[:req_llm_model]
  end

  defp request_model(_), do: nil

  defp request_provider(request) do
    case request_model(request) do
      %{provider: provider} when is_atom(provider) -> provider
      _other -> :openai
    end
  end

  defp lookup_request_model(request) do
    model_name = request.options[:model] || request.options[:id]

    if is_binary(model_name) and model_name != "" do
      case ReqLLM.model("openai:#{model_name}") do
        {:ok, model} -> model
        _ -> nil
      end
    else
      nil
    end
  end

  defp maybe_ensure_deep_research_tools(tools, model) do
    category = get_in(model, [Access.key(:extra, %{}), :category])

    case category do
      "deep_research" ->
        ensure_deep_research_tool_present(tools)

      _ ->
        tools
    end
  end

  defp ensure_deep_research_tool_present(nil) do
    Logger.info("Auto-injecting web_search tool for deep research model (no tools provided)")

    [%{"type" => "web_search"}]
  end

  defp ensure_deep_research_tool_present(tools) when is_list(tools) do
    deep_tools = ["web_search", "web_search_preview", "mcp", "file_search"]

    has_deep_tool? =
      Enum.any?(tools, fn t ->
        t["type"] in deep_tools or (is_map(t) and Map.get(t, :type) in deep_tools)
      end)

    if has_deep_tool? do
      tools
    else
      Logger.info(
        "Auto-injecting web_search tool for deep research model (tools: #{inspect(Enum.map(tools, & &1["type"]))})"
      )

      [%{"type" => "web_search"} | tools]
    end
  end

  defp encode_tool_for_responses_api(%ReqLLM.Tool{strict: strict} = tool) do
    schema = ReqLLM.Tool.to_schema(tool)
    function_def = schema["function"]

    parameters = if tool.parameter_schema == [], do: nil, else: function_def["parameters"]
    params = normalize_tool_parameters(parameters, strict)

    openai_options = ReqLLM.Tool.provider_options(tool, :openai)

    %{
      "type" => "function",
      "name" => function_def["name"],
      "description" => function_def["description"],
      "parameters" => params,
      "strict" => strict
    }
    |> ReqLLM.Providers.OpenAI.Astra.put_async(openai_options)
    |> put_defer_loading(openai_options)
  end

  defp encode_tool_for_responses_api(tool_schema) when is_map(tool_schema) do
    tool_schema = stringify_keys(tool_schema)
    tool_type = tool_schema["type"]
    tool_type = if is_atom(tool_type), do: Atom.to_string(tool_type), else: tool_type

    if tool_type in @builtin_tool_types do
      Map.put(tool_schema, "type", tool_type)
    else
      function_def = tool_schema["function"]

      if function_def do
        function_def = stringify_keys(function_def)
        name = function_def["name"]
        description = function_def["description"]
        raw_params = function_def["parameters"]
        strict = tool_strict_flag(function_def, tool_schema)
        params = normalize_tool_parameters(raw_params, strict)

        %{
          "type" => "function",
          "name" => name,
          "description" => description,
          "parameters" => params,
          "strict" => strict
        }
        |> ReqLLM.Providers.OpenAI.Astra.put_async(Map.merge(tool_schema, function_def))
      else
        name = tool_schema["name"]
        description = tool_schema["description"]
        raw_params = tool_schema["parameters"]
        strict = tool_strict_flag(tool_schema, tool_schema)
        params = normalize_tool_parameters(raw_params, strict)

        %{
          "type" => "function",
          "name" => name,
          "description" => description,
          "parameters" => params,
          "strict" => strict
        }
        |> ReqLLM.Providers.OpenAI.Astra.put_async(tool_schema)
      end
    end
  end

  # `defer_loading: true` keeps a function out of context until the model
  # finds it through the `tool_search` built-in tool.
  defp put_defer_loading(function, %{defer_loading: true}),
    do: Map.put(function, "defer_loading", true)

  defp put_defer_loading(function, %{"defer_loading" => true}),
    do: Map.put(function, "defer_loading", true)

  defp put_defer_loading(function, _options), do: function

  defp tool_strict_flag(function_def, tool_schema) do
    case function_def["strict"] do
      strict when is_boolean(strict) -> strict
      _ -> tool_schema["strict"] != false
    end
  end

  defp normalize_tool_parameters(params, true), do: normalize_parameters_for_strict(params)
  defp normalize_tool_parameters(params, false), do: normalize_parameters(params)

  defp normalize_parameters_for_strict(nil) do
    %{
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "additionalProperties" => false
    }
  end

  defp normalize_parameters_for_strict(params) when is_map(params) do
    stringified = stringify_keys(params)
    ReqLLM.Providers.OpenAI.AdapterHelpers.enforce_strict_recursive(stringified)
  end

  defp normalize_parameters(nil) do
    %{
      "type" => "object",
      "properties" => %{},
      "additionalProperties" => false
    }
  end

  defp normalize_parameters(params) when is_map(params) do
    stringify_keys(params)
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      value = if is_map(v), do: stringify_keys(v), else: v
      {key, value}
    end)
  end

  defp encode_tool_choice(nil), do: nil

  defp encode_tool_choice(%{type: "tool", name: name}) do
    %{"type" => "function", "name" => name}
  end

  defp encode_tool_choice(%{type: "function", function: %{name: name}}) do
    %{"type" => "function", "name" => name}
  end

  defp encode_tool_choice(%{"type" => "function", "function" => %{"name" => name}}) do
    %{"type" => "function", "name" => name}
  end

  defp encode_tool_choice(:auto), do: "auto"
  defp encode_tool_choice(:none), do: "none"
  defp encode_tool_choice(:required), do: "required"
  defp encode_tool_choice("auto"), do: "auto"
  defp encode_tool_choice("none"), do: "none"
  defp encode_tool_choice("required"), do: "required"
  defp encode_tool_choice(_), do: nil

  defp reasoning_input(opts_map, provider_opts) do
    effort = opts_map[:reasoning_effort]
    summary = provider_opts[:reasoning_summary]
    context = provider_opts[:reasoning_context]

    cond do
      is_nil(effort) and is_nil(summary) and is_nil(context) -> nil
      is_nil(summary) and is_nil(context) -> effort
      true -> %{effort: effort, summary: summary, context: context}
    end
  end

  defp encode_reasoning(nil), do: nil

  defp encode_reasoning(effort) when is_atom(effort),
    do: %{"effort" => Atom.to_string(effort)}

  defp encode_reasoning(effort) when is_binary(effort), do: %{"effort" => effort}

  defp encode_reasoning(%{effort: effort, summary: summary} = input) do
    %{}
    |> maybe_put_reasoning_key("effort", encode_reasoning_value(effort))
    |> maybe_put_reasoning_key("summary", encode_reasoning_value(summary))
    |> maybe_put_reasoning_key("context", encode_reasoning_value(input[:context]))
    |> case do
      empty when map_size(empty) == 0 -> nil
      reasoning -> reasoning
    end
  end

  defp encode_reasoning(_), do: nil

  defp encode_context_management(entries) when is_list(entries) and entries != [] do
    Enum.map(entries, &stringify_keys(Map.new(&1)))
  end

  defp encode_context_management(_), do: nil

  defp encode_reasoning_value(nil), do: nil
  defp encode_reasoning_value(value) when is_atom(value), do: Atom.to_string(value)
  defp encode_reasoning_value(value) when is_binary(value), do: value
  defp encode_reasoning_value(_), do: nil

  defp maybe_put_reasoning_key(map, _key, nil), do: map
  defp maybe_put_reasoning_key(map, key, value), do: Map.put(map, key, value)

  @doc false
  def encode_text_format(response_format, verbosity \\ nil)

  def encode_text_format(nil, nil), do: nil

  def encode_text_format(nil, verbosity) do
    %{"verbosity" => normalize_verbosity(verbosity)}
  end

  def encode_text_format(response_format, verbosity) when is_map(response_format) do
    response_format = stringify_keys(response_format)
    type = response_format["type"]

    base =
      case type do
        "json_schema" ->
          json_schema = stringify_keys(response_format["json_schema"])
          schema = ReqLLM.Schema.to_json(json_schema["schema"])

          %{
            "format" => %{
              "type" => "json_schema",
              "name" => json_schema["name"],
              "strict" => json_schema["strict"],
              "schema" => schema
            }
          }

        _ ->
          %{}
      end

    case {base, verbosity} do
      {b, nil} when map_size(b) == 0 -> nil
      {b, v} when map_size(b) == 0 -> %{"verbosity" => normalize_verbosity(v)}
      {b, nil} -> b
      {b, v} -> Map.put(b, "verbosity", normalize_verbosity(v))
    end
  end

  defp normalize_verbosity(v) when is_atom(v), do: Atom.to_string(v)
  defp normalize_verbosity(v) when is_binary(v), do: v

  defp decode_responses_success({req, resp}) do
    body = ReqLLM.Provider.Utils.ensure_parsed_body(resp.body)
    usage_data = response_usage(body)

    output_segments = body["output"] || []
    model = response_materialization_model(req, body)

    text = aggregate_output_segments(body, output_segments)

    thinking =
      aggregate_reasoning_segments(
        ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(output_segments)
      )

    tool_calls = extract_tool_calls_from_segments(output_segments)
    reasoning_details = extract_reasoning_details_from_segments(output_segments, model.provider)
    code_interpreter_items = extract_code_interpreter_items(output_segments)

    base_usage = response_token_usage(usage_data)

    usage = normalize_responses_usage(base_usage, body)

    refusals = extract_refusals_from_segments(output_segments)

    finish_reason =
      determine_finish_reason(
        body,
        Enum.reject(tool_calls, &ReqLLM.ToolCall.builtin?/1),
        refusals
      )

    message_metadata =
      body["id"]
      |> build_message_metadata(output_segments)
      |> put_output_replay(
        output_segments,
        model.provider,
        PersistentReasoning.replay?(body, req.options)
      )

    {object, object_meta} = maybe_extract_object(req, text, tool_calls, refusals) || {nil, %{}}

    # Stamp `api_type` so Azure Responses (which calls this decoder
    # directly via `Azure.ResponsesAPI.parse_response/3`, bypassing the
    # OpenAI dispatcher) also surfaces `openai.api.type` on OTel spans.
    # The dispatcher's `has_api_type?/1` guard prevents double-stamping
    # when the OpenAI path runs through it.
    base_provider_meta =
      body
      |> Map.drop(["id", "model", "output_text", "output", "usage"])
      |> Map.put("api_type", "responses")

    provider_meta =
      base_provider_meta
      |> Map.merge(object_meta)
      |> put_code_interpreter_meta(code_interpreter_items)
      |> put_annotations_meta(extract_annotations_from_segments(output_segments))
      |> put_refusals_meta(refusals)

    ctx = req.options[:context] || %ReqLLM.Context{messages: []}
    text_chunks = buffered_text_chunks(text, output_segments)

    chunks =
      if Map.has_key?(message_metadata, :responses_replay) or
           Enum.any?(output_segments, &tool_search_item?/1) do
        buffered_ordered_chunks(output_segments, model.provider)
      else
        buffered_response_chunks(text_chunks, thinking, tool_calls, reasoning_details)
      end

    metadata = %{
      response_id: body["id"] || "unknown",
      response_model: body["model"] || req.options[:model],
      message_metadata: message_metadata,
      object: object,
      usage: usage,
      finish_reason: finish_reason,
      provider_meta: provider_meta
    }

    case ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder.build_buffered_response(
           chunks,
           metadata,
           context: ctx,
           model: model
         ) do
      {:ok, response} -> {req, %{resp | body: response}}
      {:error, error} -> {req, error}
    end
  end

  defp tool_search_item?(%{"type" => type}), do: type in @tool_search_item_types
  defp tool_search_item?(_segment), do: false

  # Builds the message content in output order, so an item that must be
  # replayed in place, such as a compaction or tool search item, keeps its
  # position among the text and reasoning around it.
  defp buffered_ordered_chunks(segments, provider) do
    {content_chunks, _has_summary} =
      Enum.map_reduce(ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(segments), false, fn
        %{"type" => type} = item, has_summary when type in @replayed_item_types ->
          {[provider_block_chunk(item, provider)], has_summary}

        item, has_summary ->
          summary = extract_reasoning_summary([item])
          thinking = aggregate_reasoning_segments([item])

          thinking =
            if has_summary and summary != nil,
              do: @summary_part_separator <> thinking,
              else: thinking

          chunks =
            buffered_response_chunks(
              buffered_text_chunks(aggregate_output_segments(%{}, [item]), [item]),
              thinking,
              [],
              []
            )

          {chunks, has_summary or summary != nil}
      end)

    List.flatten(content_chunks) ++
      buffered_response_chunks(
        [],
        "",
        extract_tool_calls_from_segments(segments),
        extract_reasoning_details_from_segments(segments, provider)
      )
  end

  defp buffered_text_chunks(text, output_segments) do
    message_segments =
      output_segments
      |> ReqLLM.Providers.OpenAI.MultiAgent.rendered_items()
      |> Enum.filter(&assistant_message_segment?/1)
      |> dedupe_phased_messages()

    cond do
      Enum.any?(message_segments, &valid_assistant_phase?(&1["phase"])) ->
        phased_text_chunks(message_segments) ++
          direct_text_chunks(extract_direct_output_text(output_segments))

      text == "" ->
        []

      true ->
        [ReqLLM.StreamChunk.text(text)]
    end
  end

  defp phased_text_chunks(message_segments) do
    Enum.flat_map(message_segments, fn segment ->
      case message_item_text(segment) do
        "" ->
          []

        text ->
          part = ReqLLM.Message.ContentPart.text(text, segment_phase_metadata(segment))
          [ReqLLM.StreamChunk.content_part(part)]
      end
    end)
  end

  defp segment_phase_metadata(%{"phase" => phase}) when phase in @assistant_phases,
    do: %{phase: phase}

  defp segment_phase_metadata(_segment), do: %{}

  defp direct_text_chunks(nil), do: []

  defp direct_text_chunks(text),
    do: [ReqLLM.StreamChunk.content_part(ReqLLM.Message.ContentPart.text(text))]

  defp buffered_response_chunks(text_chunks, thinking, tool_calls, reasoning_details) do
    thinking_chunks = if thinking == "", do: [], else: [ReqLLM.StreamChunk.thinking(thinking)]

    tool_chunks =
      tool_calls
      |> Enum.with_index()
      |> Enum.map(&buffered_tool_call_chunk/1)

    reasoning_chunks =
      if reasoning_details == [] do
        []
      else
        [ReqLLM.StreamChunk.meta(%{reasoning_details: reasoning_details})]
      end

    thinking_chunks ++ text_chunks ++ tool_chunks ++ reasoning_chunks
  end

  defp buffered_tool_call_chunk({%ReqLLM.ToolCall{} = tool_call, index}) do
    metadata =
      %{id: tool_call.id, index: index, buffered_arguments: ReqLLM.ToolCall.args_json(tool_call)}
      |> Map.merge(ReqLLM.ToolCall.metadata(tool_call))
      |> ReqLLM.ToolCall.put_builtin_flag(ReqLLM.ToolCall.builtin?(tool_call))

    ReqLLM.StreamChunk.tool_call(ReqLLM.ToolCall.name(tool_call), %{}, metadata)
  end

  defp response_materialization_model(req, body) do
    request_model(req) ||
      %LLMDB.Model{
        provider: :openai,
        id: body["model"] || req.options[:model] || req.options[:id] || "unknown"
      }
  end

  defp build_message_metadata(response_id, output_segments) do
    %{response_id: response_id}
    |> Map.merge(extract_assistant_phase_metadata(output_segments))
  end

  defp maybe_extract_object(_req, _text, _tool_calls, [_ | _]), do: nil

  defp maybe_extract_object(req, text, tool_calls, _refusals) do
    case req.options[:operation] do
      :object ->
        compiled_schema = req.options[:compiled_schema]

        case extract_object_payload(text, tool_calls, req.options) do
          {:ok, parsed_object} when is_map(parsed_object) ->
            case validate_object(parsed_object, compiled_schema) do
              {:ok, _} -> {parsed_object, %{}}
              {:error, reason} -> {nil, %{object_parse_error: reason}}
            end

          {:ok, _} ->
            {nil, %{object_parse_error: :not_an_object}}

          {:error, reason} ->
            {nil, %{object_parse_error: reason}}

          :none ->
            {nil, %{}}
        end

      _ ->
        nil
    end
  end

  defp extract_object_payload(text, _tool_calls, opts) when is_binary(text) and text != "" do
    case ReqLLM.JSON.decode(text, opts) do
      {:ok, parsed_object} -> {:ok, parsed_object}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp extract_object_payload(_text, tool_calls, opts) do
    case Enum.find(tool_calls, &ReqLLM.ToolCall.matches_name?(&1, "structured_output")) do
      nil ->
        :none

      tool_call ->
        case ReqLLM.ToolCall.args_map(tool_call, opts) do
          nil -> {:error, :invalid_json}
          parsed_object -> {:ok, parsed_object}
        end
    end
  end

  defp validate_object(object, compiled_schema_result) when not is_nil(compiled_schema_result) do
    # compiled_schema_result is from Schema.compile/1 which returns %{schema: ..., compiled: ...}
    # Extract the actual compiled NimbleOptions schema, or handle map pass-through (compiled: nil)
    case compiled_schema_result do
      %{compiled: nil} ->
        # Map-based schema (JSON Schema pass-through), no validation
        {:ok, object}

      %{compiled: compiled} when not is_nil(compiled) ->
        # Convert string keys to atoms for validation (recursively for nested maps)
        keyword_data =
          object
          |> Enum.map(fn {k, v} ->
            key = if is_binary(k), do: String.to_existing_atom(k), else: k
            {key, deep_atomize_keys(v)}
          end)

        case NimbleOptions.validate(keyword_data, compiled) do
          {:ok, _validated} -> {:ok, object}
          {:error, _} -> {:error, :validation_failed}
        end

      _ ->
        {:ok, object}
    end
  rescue
    ArgumentError ->
      # String keys don't exist as atoms
      {:error, :invalid_keys}
  end

  defp validate_object(object, nil), do: {:ok, object}

  defp deep_atomize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      key = if is_binary(k), do: String.to_existing_atom(k), else: k
      {key, deep_atomize_keys(v)}
    end)
  end

  defp deep_atomize_keys(list) when is_list(list), do: Enum.map(list, &deep_atomize_keys/1)
  defp deep_atomize_keys(value), do: value

  defp aggregate_output_segments(body, segments) do
    body =
      if ReqLLM.Providers.OpenAI.MultiAgent.attributed?(segments),
        do: Map.delete(body, "output_text"),
        else: body

    segments = ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(segments)

    texts = [
      body["output_text"],
      extract_from_message_segments(segments),
      extract_direct_output_text(segments)
    ]

    texts
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  defp extract_from_message_segments(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "message"))
    |> dedupe_phased_messages()
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.filter(&(&1["type"] in @message_text_types))
      |> Enum.map(&extract_text_field/1)
    end)
    |> Enum.join()
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp dedupe_phased_messages([
         %{"phase" => "commentary", "content" => content} = commentary,
         %{"phase" => "final_answer", "content" => content} | rest
       ]) do
    [%{commentary | "phase" => "final_answer"} | rest]
  end

  defp dedupe_phased_messages(messages), do: messages

  defp extract_assistant_phase_metadata(segments) when is_list(segments) do
    message_segments =
      segments
      |> Enum.filter(&assistant_message_segment?/1)
      |> dedupe_phased_messages()

    if message_segments != [] and
         Enum.all?(message_segments, &valid_assistant_phase?(Map.get(&1, "phase"))) do
      phase_items =
        message_segments
        |> Enum.map(&phase_item_from_segment/1)
        |> Enum.reject(&is_nil/1)

      case phase_items do
        [] ->
          %{}

        [%{"phase" => phase}] ->
          %{phase: phase}

        items ->
          %{phase_items: items}
      end
    else
      %{}
    end
  end

  defp extract_assistant_phase_metadata(_), do: %{}

  defp assistant_message_segment?(%{"type" => "message"}), do: true
  defp assistant_message_segment?(_), do: false

  defp phase_item_from_segment(segment) when is_map(segment) do
    content = normalize_phase_item_content(segment["content"])

    if content == [] do
      nil
    else
      %{"phase" => segment["phase"], "content" => content}
    end
  end

  defp extract_direct_output_text(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "output_text"))
    |> Enum.map_join("", &extract_text_field/1)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_text_field(%{"text" => text}) when is_binary(text), do: text
  defp extract_text_field(%{"content" => content}) when is_binary(content), do: content

  defp extract_text_field(%{"type" => "refusal", "refusal" => refusal}) when is_binary(refusal),
    do: refusal

  defp extract_text_field(_), do: ""

  defp normalize_phase_item_content(content) when is_list(content) do
    Enum.flat_map(content, fn
      %ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text) and text != "" ->
        [%{"type" => "output_text", "text" => text}]

      %{type: :text, text: text} when is_binary(text) and text != "" ->
        [%{"type" => "output_text", "text" => text}]

      %{"type" => type} = part when type in @message_text_types ->
        text = extract_text_field(part)

        if text == "" do
          []
        else
          [%{"type" => "output_text", "text" => text}]
        end

      _ ->
        []
    end)
  end

  defp normalize_phase_item_content(_), do: []

  defp aggregate_reasoning_segments(segments) do
    reasoning_parts = [
      extract_reasoning_summary(segments),
      extract_reasoning_content(segments)
    ]

    reasoning_parts
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  defp extract_reasoning_summary(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "reasoning"))
    |> Enum.map(& &1["summary"])
    |> Enum.map(&extract_summary_text/1)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(@summary_part_separator)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_reasoning_content(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "reasoning"))
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.map(& &1["text"])
      |> Enum.reject(&is_nil/1)
    end)
    |> Enum.join()
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_tool_calls_from_segments(segments) do
    Enum.flat_map(segments, fn
      %{"type" => "function_call"} = seg ->
        [function_call_segment_to_tool_call(seg)]

      %{"type" => type} = seg when is_binary(type) ->
        if Map.has_key?(@tool_call_atom_keys, type),
          do: [builtin_call_segment_to_tool_call(seg, type)],
          else: []

      _ ->
        []
    end)
  end

  defp function_call_segment_to_tool_call(seg) do
    args_json = normalize_arguments_json(seg["arguments"])
    id = seg["call_id"] || seg["id"]
    name = seg["name"] || "unknown"

    ReqLLM.ToolCall.new(id, name, args_json)
    |> ReqLLM.ToolCall.put_metadata(function_call_item_metadata(seg))
    |> ReqLLM.ToolCall.put_metadata(ReqLLM.Providers.OpenAI.MultiAgent.metadata(seg))
  end

  defp builtin_call_segment_to_tool_call(seg, type) do
    id = seg["id"] || seg["call_id"]

    args_json =
      seg
      |> Map.drop(["id", "call_id", "type", "status"])
      |> Jason.encode!()

    ReqLLM.ToolCall.new_builtin(id, type, args_json)
    |> ReqLLM.ToolCall.put_metadata(builtin_status_metadata(seg))
    |> ReqLLM.ToolCall.put_metadata(ReqLLM.Providers.OpenAI.MultiAgent.metadata(seg))
  end

  # The provider's terminal status for a builtin call (`completed`,
  # `failed`, `incomplete`). It stays off the wire arguments — the item is
  # not replayable anyway — and rides on the tool call's metadata so the
  # OTel bridge can tell a failed web search from one that found nothing.
  defp builtin_status_metadata(item) do
    case item["status"] || item[:status] do
      status when is_binary(status) -> %{status: status}
      _ -> %{}
    end
  end

  defp extract_reasoning_details_from_segments(segments, provider) do
    segments
    |> Enum.filter(&(&1["type"] == "reasoning"))
    |> Enum.with_index()
    |> Enum.map(fn {seg, index} ->
      summary_text = extract_summary_text(seg["summary"])

      %ReqLLM.Message.ReasoningDetails{
        text: summary_text,
        signature: seg["encrypted_content"],
        encrypted?: seg["encrypted_content"] != nil,
        provider: provider,
        format: "openai-responses-v1",
        index: index,
        provider_data:
          %{"id" => seg["id"], "type" => "reasoning"}
          |> maybe_put_summary_parts(seg["summary"])
      }
    end)
  end

  defp extract_summary_text(nil), do: nil
  defp extract_summary_text(summary) when is_binary(summary), do: summary

  defp extract_summary_text(summary) when is_list(summary) do
    summary
    |> Enum.filter(&(&1["type"] == "summary_text"))
    |> Enum.map(& &1["text"])
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(@summary_part_separator)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_summary_text(_), do: nil

  defp extract_code_interpreter_items(segments) when is_list(segments) do
    Enum.filter(segments, &code_interpreter_item?/1)
  end

  defp extract_code_interpreter_items(_), do: []

  defp code_interpreter_item?(%{"type" => "code_interpreter" <> _}), do: true
  defp code_interpreter_item?(%{type: "code_interpreter" <> _}), do: true
  defp code_interpreter_item?(_), do: false

  defp put_code_interpreter_meta(provider_meta, []), do: provider_meta

  defp put_code_interpreter_meta(provider_meta, items) when is_list(items) do
    Map.put(provider_meta, "code_interpreter", %{"items" => items})
  end

  defp extract_annotations_from_segments(segments) when is_list(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "message"))
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.filter(&(is_map(&1) and &1["type"] in ["output_text", "text"]))
      |> Enum.flat_map(&ReqLLM.Provider.Defaults.normalize_openai_annotations(&1["annotations"]))
    end)
  end

  defp extract_annotations_from_segments(_), do: []

  defp put_annotations_meta(provider_meta, []), do: provider_meta

  defp put_annotations_meta(provider_meta, annotations) when is_list(annotations) do
    Map.put(provider_meta, "annotations", annotations)
  end

  defp extract_refusals_from_segments(segments) when is_list(segments) do
    for %{"type" => "message"} = segment <- segments,
        ReqLLM.Providers.OpenAI.MultiAgent.root_item?(segment),
        %{"type" => "refusal", "refusal" => refusal} <- segment["content"] || [],
        is_binary(refusal) and refusal != "",
        do: refusal
  end

  defp extract_refusals_from_segments(_), do: []

  defp put_refusals_meta(provider_meta, []), do: provider_meta

  defp put_refusals_meta(provider_meta, refusals) when is_list(refusals) do
    Map.put(provider_meta, "refusals", refusals)
  end

  defp normalize_arguments_json(nil), do: "{}"
  defp normalize_arguments_json(""), do: "{}"

  defp normalize_arguments_json(json) when is_binary(json) do
    trimmed = String.trim(json)

    case Jason.decode(trimmed) do
      {:ok, _} -> trimmed
      {:error, _} -> trimmed
    end
  end

  defp normalize_arguments_json(_), do: "{}"

  defp normalize_responses_usage(usage, response_data) do
    usage_data = response_usage(response_data)

    reasoning_tokens =
      first_usage_counter(
        [
          usage_data["reasoning_tokens"],
          usage_detail(usage_data, "output_tokens_details", "reasoning_tokens"),
          usage_detail(usage_data, "completion_tokens_details", "reasoning_tokens")
        ],
        0
      )

    cached_tokens =
      first_usage_counter(
        [
          usage_detail(usage_data, "input_tokens_details", "cached_tokens"),
          usage_detail(usage_data, "prompt_tokens_details", "cached_tokens")
        ],
        0
      )

    cache_creation_tokens =
      first_usage_counter(
        [
          usage_detail(usage_data, "input_tokens_details", "cache_write_tokens"),
          usage_detail(usage_data, "prompt_tokens_details", "cache_write_tokens")
        ],
        nil
      )

    reported =
      put_cache_reported(
        %{
          input: not is_nil(Map.get(usage_data, "input_tokens")),
          output: not is_nil(Map.get(usage_data, "output_tokens"))
        },
        response_data,
        usage_data
      )

    usage =
      usage
      |> Map.put(:cached_tokens, cached_tokens)
      |> Map.put(:reasoning_tokens, reasoning_tokens)
      |> Map.put(:usage_reported, reported)
      |> maybe_put_cache_creation_tokens(cache_creation_tokens)
      |> maybe_put_provider_cost(usage_data)
      |> maybe_mark_invalid_usage_details(usage_data)

    tool_call_counts = extract_tool_call_counts(response_data)

    if map_size(tool_call_counts) > 0 do
      merge_tool_usage_counts(usage, tool_call_counts)
    else
      usage
    end
  end

  # cache_read and cache_write say whether the usage object held the count, at
  # any value including zero. A response with no usage object leaves them out.
  defp put_cache_reported(reported, %{"usage" => usage}, usage_data) when is_map(usage) do
    Map.merge(reported, %{
      cache_read: usage_detail_present?(usage_data, "cached_tokens"),
      cache_write: usage_detail_present?(usage_data, "cache_write_tokens")
    })
  end

  defp put_cache_reported(reported, _response_data, _usage_data), do: reported

  defp usage_detail_present?(usage_data, field) do
    Enum.any?(["input_tokens_details", "prompt_tokens_details"], fn details ->
      not is_nil(usage_detail(usage_data, details, field))
    end)
  end

  defp maybe_put_cache_creation_tokens(usage, nil), do: usage

  defp maybe_put_cache_creation_tokens(usage, tokens),
    do: Map.put(usage, :cache_creation_tokens, tokens)

  # Gateways such as LiteLLM report the request's charge in `usage.cost`.
  defp maybe_put_provider_cost(usage, usage_data) do
    case ReqLLM.Usage.ProviderCost.from_usage(usage_data) do
      nil -> usage
      provider_cost -> Map.put(usage, :provider_cost, provider_cost)
    end
  end

  # The Responses API returns "completed" status even when the model refused or
  # called tools, so both are read from the output instead.
  defp determine_finish_reason(body, tool_calls, refusals) do
    case body["status"] do
      "completed" ->
        cond do
          refusals != [] -> :content_filter
          tool_calls != [] -> :tool_calls
          true -> :stop
        end

      "incomplete" ->
        reason = get_in(body, ["incomplete_details", "reason"]) || "length"
        normalize_finish_reason(reason)

      _ ->
        :stop
    end
  end

  defp extract_tool_call_counts(response_data) do
    output_counts = count_tool_calls_from_output(response_data)
    usage_counts = extract_tool_calls_from_usage(response_data)
    merge_tool_counts(output_counts, usage_counts)
  end

  defp count_tool_calls_from_output(response_data) do
    output = response_data["output"] || []

    Enum.reduce(output, %{}, fn item, acc ->
      item_type = item["type"]

      if is_binary(item_type) do
        tool = tool_usage_key_from_call_type(item_type)

        if tool do
          Map.update(acc, tool, 1, &(&1 + 1))
        else
          acc
        end
      else
        acc
      end
    end)
  end

  defp extract_tool_calls_from_usage(response_data) do
    usage = response_usage(response_data)

    details =
      Map.get(usage, "server_side_tool_usage_details") ||
        Map.get(usage, "server_side_tool_usage") ||
        %{}

    server_tool_use = Map.get(usage, "server_tool_use") || %{}

    counts_from_details = extract_tool_counts_from_map(details, "_calls")
    counts_from_requests = extract_tool_counts_from_map(server_tool_use, "_requests")
    merge_tool_counts(counts_from_details, counts_from_requests)
  end

  defp response_usage(%{"usage" => usage}) when is_map(usage), do: usage
  defp response_usage(_response_data), do: %{}

  defp terminal_response(%{"response" => response}) when is_map(response), do: response
  defp terminal_response(_data), do: %{}

  defp response_token_usage(usage) do
    input = first_usage_counter([Map.get(usage, "input_tokens")], 0)
    output = first_usage_counter([Map.get(usage, "output_tokens")], 0)

    total =
      first_usage_counter([Map.get(usage, "total_tokens")], response_total_tokens(input, output))

    %{input_tokens: input, output_tokens: output, total_tokens: total}
  end

  defp response_total_tokens(input, output) when is_number(input) and is_number(output),
    do: input + output

  defp response_total_tokens(_input, _output), do: nil

  defp first_usage_counter(values, default) do
    case Enum.find(values, &(not is_nil(&1))) do
      nil -> default
      value -> ReqLLM.Usage.Normalize.normalize_counter(value)
    end
  end

  defp usage_detail(usage, key, field) do
    case Map.get(usage, key) do
      details when is_map(details) -> Map.get(details, field)
      _ -> nil
    end
  end

  defp maybe_mark_invalid_usage_details(usage, usage_data) do
    valid_maps? =
      Enum.all?(
        [
          "input_tokens_details",
          "output_tokens_details",
          "prompt_tokens_details",
          "completion_tokens_details",
          "server_side_tool_usage_details",
          "server_side_tool_usage",
          "server_tool_use"
        ],
        fn key ->
          value = Map.get(usage_data, key)
          is_nil(value) or is_map(value)
        end
      )

    valid_counts? =
      valid_tool_counts?(Map.get(usage_data, "server_side_tool_usage_details"), "_calls") and
        valid_tool_counts?(Map.get(usage_data, "server_side_tool_usage"), "_calls") and
        valid_tool_counts?(Map.get(usage_data, "server_tool_use"), "_requests")

    if valid_maps? and valid_counts?,
      do: usage,
      else: Map.put(usage, :billing_usage_complete, false)
  end

  defp valid_tool_counts?(nil, _suffix), do: true

  defp valid_tool_counts?(counts, suffix) when is_map(counts) do
    Enum.all?(counts, fn {key, value} ->
      key = tool_count_key(key)
      count = ReqLLM.Usage.Normalize.normalize_counter(value)

      not is_binary(key) or not String.ends_with?(key, suffix) or
        (is_number(count) and count >= 0)
    end)
  end

  defp valid_tool_counts?(_counts, _suffix), do: false

  defp extract_tool_counts_from_map(map, suffix) when is_map(map) and is_binary(suffix) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      key_string = tool_count_key(key)
      count = ReqLLM.Usage.Normalize.normalize_counter(value)

      cond do
        not is_binary(key_string) or not String.ends_with?(key_string, suffix) ->
          acc

        not (is_number(count) and count > 0) ->
          acc

        true ->
          base = String.replace_suffix(key_string, suffix, "")
          tool = tool_usage_key(base)
          update_tool_count(acc, tool, count)
      end
    end)
  end

  defp extract_tool_counts_from_map(_map, _suffix), do: %{}

  defp tool_count_key(key) when is_binary(key), do: key
  defp tool_count_key(key) when is_atom(key), do: Atom.to_string(key)
  defp tool_count_key(_key), do: nil

  defp merge_tool_counts(left, right) when is_map(left) and is_map(right) do
    Enum.reduce(right, left, fn {tool, count}, acc ->
      update_tool_count(acc, tool, count)
    end)
  end

  defp merge_tool_counts(left, _right), do: left

  defp update_tool_count(counts, nil, _count), do: counts

  defp update_tool_count(counts, tool, count)
       when is_map(counts) and is_number(count) and count > 0 do
    existing = Map.get(counts, tool, 0)
    Map.put(counts, tool, max(existing, count))
  end

  defp update_tool_count(counts, _tool, _count), do: counts

  defp normalize_finish_reason("stop"), do: :stop
  defp normalize_finish_reason("length"), do: :length
  defp normalize_finish_reason("max_tokens"), do: :length
  defp normalize_finish_reason("max_output_tokens"), do: :length
  defp normalize_finish_reason("tool_calls"), do: :tool_calls
  defp normalize_finish_reason("content_filter"), do: :content_filter
  defp normalize_finish_reason(_), do: :error

  @doc false
  def build_responses_body_from_chunks(chunks, model) do
    state =
      Enum.reduce(
        chunks,
        %{
          text: "",
          reasoning: "",
          tool_calls: %{},
          tool_call_order: [],
          usage: nil,
          finish_reason: nil,
          response_id: nil
        },
        &accumulate_chunk_to_state/2
      )

    output_segments = []

    output_segments =
      if state.reasoning == "" do
        output_segments
      else
        [
          %{
            "type" => "reasoning",
            "content" => [%{"type" => "text", "text" => state.reasoning}]
          }
          | output_segments
        ]
      end

    tool_segments =
      Enum.map(state.tool_call_order, fn key ->
        tc = state.tool_calls[key]

        %{
          "type" => "function_call",
          "id" => tc.id || "call_#{key}",
          "name" => tc.name || "unknown",
          "arguments" => tc.arguments || "{}"
        }
        |> ReqLLM.Providers.OpenAI.Astra.put_async(tc)
      end)

    output_segments = output_segments ++ tool_segments

    response_id = state.response_id || "resp_stream_#{System.unique_integer([:positive])}"

    body = %{
      "id" => response_id,
      "model" => model,
      "status" => if(state.finish_reason == :stop, do: "completed", else: "incomplete"),
      "output" => output_segments
    }

    body =
      if state.text == "" do
        body
      else
        Map.put(body, "output_text", state.text)
      end

    body =
      if state.usage do
        Map.put(body, "usage", state.usage)
      else
        body
      end

    body
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :content, text: text}, state) do
    %{state | text: state.text <> text}
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :thinking, text: text}, state) do
    %{state | reasoning: state.reasoning <> text}
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :tool_call} = chunk, state) do
    # Get tool call ID from metadata
    tool_id = chunk.metadata[:id] || chunk.metadata[:call_id]
    key = chunk.metadata[:index] || tool_id || 0

    existing = Map.get(state.tool_calls, key, %{})

    updated =
      %{
        id: tool_id || existing[:id],
        name: chunk.name || existing[:name],
        arguments: merge_tool_arguments(existing[:arguments], chunk.arguments)
      }
      |> Map.merge(ReqLLM.Providers.OpenAI.Astra.async_metadata(chunk.metadata))

    order =
      if key in state.tool_call_order,
        do: state.tool_call_order,
        else: state.tool_call_order ++ [key]

    %{state | tool_calls: Map.put(state.tool_calls, key, updated), tool_call_order: order}
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :meta, metadata: meta}, state) do
    state
    |> maybe_put_usage(meta[:usage])
    |> maybe_put_finish(meta[:finish_reason])
    |> maybe_put_response_id(meta[:response_id])
    |> maybe_put_tool_metadata(meta[:tool_call_metadata])
  end

  defp accumulate_chunk_to_state(_chunk, state), do: state

  defp maybe_put_tool_metadata(state, %{index: index, metadata: metadata}) do
    case Map.fetch(state.tool_calls, index) do
      {:ok, call} ->
        %{state | tool_calls: Map.put(state.tool_calls, index, Map.merge(call, metadata))}

      :error ->
        state
    end
  end

  defp maybe_put_tool_metadata(state, _metadata), do: state

  defp merge_tool_arguments(nil, new), do: new
  defp merge_tool_arguments(existing, nil), do: existing

  defp merge_tool_arguments(existing, new) when is_binary(existing) and is_binary(new) do
    existing <> new
  end

  defp merge_tool_arguments(existing, new) when is_map(new) do
    merge_tool_arguments(existing, Jason.encode!(new))
  end

  defp merge_tool_arguments(existing, _new), do: existing

  defp maybe_put_usage(state, nil), do: state

  defp maybe_put_usage(state, usage) do
    normalized =
      Map.update(
        usage,
        :reasoning_tokens,
        usage[:reasoning] || usage[:thinking_tokens] || 0,
        & &1
      )

    %{state | usage: normalized}
  end

  defp maybe_put_finish(state, nil), do: state
  defp maybe_put_finish(state, reason), do: %{state | finish_reason: reason}

  defp maybe_put_response_id(state, nil), do: state
  defp maybe_put_response_id(state, id), do: %{state | response_id: id}

  defp valid_assistant_phase?(phase) when phase in @assistant_phases, do: true
  defp valid_assistant_phase?(_), do: false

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

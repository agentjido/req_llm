defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder do
  @moduledoc false

  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ItemTypes
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ToolEncoder

  @tool_call_atom_keys ItemTypes.tool_call_atom_keys()
  @assistant_phases ItemTypes.assistant_phases()
  @message_text_types ["output_text", "text", "refusal"]
  @full_replay_item_types ItemTypes.full_replay_item_types()
  @replayed_item_types ItemTypes.replayed_item_types()
  @summary_part_separator "\n\n"

  @type finish_reason :: :stop | :length | :tool_calls | :content_filter | :error

  defp maybe_put_summary_parts(provider_data, parts) when is_list(parts) and parts != [],
    do: Map.put(provider_data, "summary", parts)

  defp maybe_put_summary_parts(provider_data, _parts), do: provider_data

  @spec provider_block_chunk(map(), atom()) :: ReqLLM.StreamChunk.t()
  def provider_block_chunk(item, provider) do
    ReqLLM.StreamChunk.content_part(
      ReqLLM.Message.ContentPart.provider_block(provider, ToolEncoder.stringify_keys(item))
    )
  end

  @spec put_output_replay(map(), [map()], atom(), boolean()) :: map()
  def put_output_replay(metadata, [], _provider, _persistent), do: metadata

  def put_output_replay(metadata, segments, provider, persistent) do
    if persistent or Enum.any?(segments, &(&1["type"] in @full_replay_item_types)) or
         ReqLLM.Providers.OpenAI.MultiAgent.attributed?(segments) do
      Map.put(metadata, :responses_replay, %{provider: provider, items: segments})
    else
      metadata
    end
  end

  @spec message_item_text(term()) :: String.t()
  def message_item_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.filter(&(&1["type"] in @message_text_types))
    |> Enum.map_join("", &extract_text_field/1)
  end

  def message_item_text(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&((Map.get(&1, :type) || Map.get(&1, "type")) in @message_text_types))
    |> Enum.map_join("", &extract_text_field/1)
  end

  def message_item_text(_), do: ""

  # Builds the message content in output order, so an item that must be
  # replayed in place, such as a compaction or tool search item, keeps its
  # position among the text and reasoning around it.
  @spec buffered_ordered_chunks([map()], atom()) :: [ReqLLM.StreamChunk.t()]
  def buffered_ordered_chunks(segments, provider) do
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

  @spec buffered_text_chunks(String.t(), [map()]) :: [ReqLLM.StreamChunk.t()]
  def buffered_text_chunks(text, output_segments) do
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

  @spec buffered_response_chunks(
          [ReqLLM.StreamChunk.t()],
          String.t(),
          [ReqLLM.ToolCall.t()],
          [ReqLLM.Message.ReasoningDetails.t()]
        ) :: [ReqLLM.StreamChunk.t()]
  def buffered_response_chunks(text_chunks, thinking, tool_calls, reasoning_details) do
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

  @spec build_message_metadata(String.t() | nil, [map()]) :: map()
  def build_message_metadata(response_id, output_segments) do
    %{response_id: response_id}
    |> Map.merge(extract_assistant_phase_metadata(output_segments))
  end

  @spec maybe_extract_object(
          Req.Request.t() | %{options: map()},
          String.t(),
          [ReqLLM.ToolCall.t()],
          [String.t()]
        ) :: {map() | nil, map()} | nil
  def maybe_extract_object(_req, _text, _tool_calls, [_ | _]), do: nil

  def maybe_extract_object(req, text, tool_calls, _refusals) do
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

  @spec aggregate_output_segments(map(), [map()]) :: String.t()
  def aggregate_output_segments(body, segments) do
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

  @spec extract_assistant_phase_metadata(term()) :: map()
  def extract_assistant_phase_metadata(segments) when is_list(segments) do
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

  def extract_assistant_phase_metadata(_), do: %{}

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

  @spec normalize_phase_item_content(term()) :: [map()]
  def normalize_phase_item_content(content) when is_list(content) do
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

  def normalize_phase_item_content(_), do: []

  @spec aggregate_reasoning_segments([map()]) :: String.t()
  def aggregate_reasoning_segments(segments) do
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

  @spec extract_tool_calls_from_segments([map()]) :: [ReqLLM.ToolCall.t()]
  def extract_tool_calls_from_segments(segments) do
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
    |> ReqLLM.ToolCall.put_metadata(ToolEncoder.function_call_item_metadata(seg))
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
  @spec builtin_status_metadata(map()) :: %{optional(:status) => String.t()}
  def builtin_status_metadata(item) do
    case item["status"] || item[:status] do
      status when is_binary(status) -> %{status: status}
      _ -> %{}
    end
  end

  @spec extract_reasoning_details_from_segments([map()], atom()) ::
          [ReqLLM.Message.ReasoningDetails.t()]
  def extract_reasoning_details_from_segments(segments, provider) do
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

  @spec extract_code_interpreter_items(term()) :: [map()]
  def extract_code_interpreter_items(segments) when is_list(segments) do
    Enum.filter(segments, &code_interpreter_item?/1)
  end

  def extract_code_interpreter_items(_), do: []

  @spec code_interpreter_item?(term()) :: boolean()
  def code_interpreter_item?(%{"type" => "code_interpreter" <> _}), do: true
  def code_interpreter_item?(%{type: "code_interpreter" <> _}), do: true
  def code_interpreter_item?(_), do: false

  @spec put_code_interpreter_meta(map(), [map()]) :: map()
  def put_code_interpreter_meta(provider_meta, []), do: provider_meta

  def put_code_interpreter_meta(provider_meta, items) when is_list(items) do
    Map.put(provider_meta, "code_interpreter", %{"items" => items})
  end

  @spec extract_annotations_from_segments(term()) :: [map()]
  def extract_annotations_from_segments(segments) when is_list(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "message"))
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.filter(&(is_map(&1) and &1["type"] in ["output_text", "text"]))
      |> Enum.flat_map(&ReqLLM.Provider.Defaults.normalize_openai_annotations(&1["annotations"]))
    end)
  end

  def extract_annotations_from_segments(_), do: []

  @spec put_annotations_meta(map(), [map()]) :: map()
  def put_annotations_meta(provider_meta, []), do: provider_meta

  def put_annotations_meta(provider_meta, annotations) when is_list(annotations) do
    Map.put(provider_meta, "annotations", annotations)
  end

  @spec extract_refusals_from_segments(term()) :: [String.t()]
  def extract_refusals_from_segments(segments) when is_list(segments) do
    for %{"type" => "message"} = segment <- segments,
        ReqLLM.Providers.OpenAI.MultiAgent.root_item?(segment),
        %{"type" => "refusal", "refusal" => refusal} <- segment["content"] || [],
        is_binary(refusal) and refusal != "",
        do: refusal
  end

  def extract_refusals_from_segments(_), do: []

  @spec put_refusals_meta(map(), [String.t()]) :: map()
  def put_refusals_meta(provider_meta, []), do: provider_meta

  def put_refusals_meta(provider_meta, refusals) when is_list(refusals) do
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

  # The Responses API returns "completed" status even when the model refused or
  # called tools, so both are read from the output instead.
  @spec determine_finish_reason(map(), [ReqLLM.ToolCall.t()], [String.t()]) :: finish_reason()
  def determine_finish_reason(body, tool_calls, refusals) do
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

  @spec normalize_finish_reason(term()) :: finish_reason()
  def normalize_finish_reason("stop"), do: :stop
  def normalize_finish_reason("length"), do: :length
  def normalize_finish_reason("max_tokens"), do: :length
  def normalize_finish_reason("max_output_tokens"), do: :length
  def normalize_finish_reason("tool_calls"), do: :tool_calls
  def normalize_finish_reason("content_filter"), do: :content_filter
  def normalize_finish_reason(_), do: :error

  @spec valid_assistant_phase?(term()) :: boolean()
  def valid_assistant_phase?(phase) when phase in @assistant_phases, do: true
  def valid_assistant_phase?(_), do: false
end

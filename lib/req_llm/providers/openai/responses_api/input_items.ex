defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.InputItems do
  @moduledoc false

  require Logger

  import ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder,
    only: [normalize_phase_item_content: 1]

  import ReqLLM.Providers.OpenAI.ResponsesAPI.Shared,
    only: [maybe_put_string: 3, valid_assistant_phase?: 1]

  @responses_item_providers [:openai, :openai_codex, :azure, :meta]
  @tool_search_item_types ["tool_search_call", "tool_search_output"]
  @replayed_item_types ["compaction" | @tool_search_item_types]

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

  # Output items the API expects back unchanged and in place: compaction
  # items, and the `tool_search_call` / `tool_search_output` pair a hosted
  # tool search produces.
  defp replayed_item_part?(%ReqLLM.Message.ContentPart{type: :provider_block, metadata: metadata}) do
    block_type = Map.get(metadata, :block_type) || Map.get(metadata, "block_type")
    block_type in @replayed_item_types
  end

  defp replayed_item_part?(_part), do: false

  defp push_input_items(reversed_input, items) do
    Enum.reverse(items, reversed_input)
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

  @doc false
  def encode_tool_outputs(outputs) when is_list(outputs) do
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

  defp put_namespace(item, metadata) do
    case Map.get(metadata, :namespace) || Map.get(metadata, "namespace") do
      namespace when is_binary(namespace) and namespace != "" ->
        Map.put(item, "namespace", namespace)

      _ ->
        item
    end
  end
end

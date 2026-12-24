defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.InputEncoder do
  @moduledoc false

  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ItemTypes
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder

  @replayed_item_types ItemTypes.replayed_item_types()

  @spec encode_ordered_assistant_items(ReqLLM.Message.t(), atom()) :: [map()]
  def encode_ordered_assistant_items(msg, target_provider) do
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

  @spec encode_tool_message_inline(ReqLLM.Message.t()) :: map()
  def encode_tool_message_inline(%ReqLLM.Message{role: :tool} = msg) do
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

  @spec encode_assistant_message_items(ReqLLM.Message.t()) :: [map()]
  def encode_assistant_message_items(%ReqLLM.Message{} = msg) do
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
    do: ResponseDecoder.valid_assistant_phase?(phase)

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
      content = ResponseDecoder.normalize_phase_item_content(item["content"])

      if ResponseDecoder.valid_assistant_phase?(phase) and content != [] do
        [%{"role" => "assistant", "phase" => phase, "content" => content}]
      else
        []
      end
    end)
  end

  defp encode_phase_items_from_metadata(_), do: []

  defp maybe_put_assistant_phase(item, %{phase: phase}) when is_binary(phase) do
    if ResponseDecoder.valid_assistant_phase?(phase) do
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

  @spec encode_input_content_part(term(), String.t()) :: [map()]
  def encode_input_content_part(
        %ReqLLM.Message.ContentPart{type: :text, text: text, metadata: metadata},
        type
      ) do
    block =
      %{"type" => type, "text" => text}
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [block]
  end

  def encode_input_content_part(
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

  def encode_input_content_part(
        %ReqLLM.Message.ContentPart{type: :image_url, url: url, metadata: metadata},
        _type
      ) do
    block =
      %{"type" => "input_image", "image_url" => url}
      |> maybe_put_image_detail(metadata)
      |> maybe_put_prompt_cache_breakpoint(metadata)

    [block]
  end

  def encode_input_content_part(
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

  def encode_input_content_part(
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

  def encode_input_content_part(_, _type), do: []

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

  @spec maybe_put_string(map(), String.t(), term()) :: map()
  def maybe_put_string(map, _key, nil), do: map
  def maybe_put_string(map, key, value), do: Map.put(map, key, value)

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
end

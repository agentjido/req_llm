defmodule ReqLLM.Providers.Anthropic.Context do
  @moduledoc """
  Anthropic-specific context encoding for the Messages API format.

  Handles encoding ReqLLM contexts to Anthropic's Messages API format.

  ## Key Differences from OpenAI

  - Uses content blocks instead of simple strings
  - System messages are extracted to top-level `system` parameter
  - Tool calls are represented as content blocks with type "tool_use"
  - Server-side tool blocks the API returned (`server_tool_use`,
    `tool_search_tool_result`) ride along as `ContentPart` `:provider_block`s
    and are replayed verbatim in their original position
  - Tool results must be in "user" role messages (Anthropic only accepts "user" or "assistant" roles)
  - Different parameter names (stop_sequences vs stop)

  ## Message Format

      %{
        model: "claude-sonnet-4-5-20250929",
        system: "You are a helpful assistant",
        messages: [
          %{role: "user", content: "What's the weather?"},
          %{role: "assistant", content: [
            %{type: "text", text: "I'll check that for you."},
            %{type: "tool_use", id: "toolu_123", name: "get_weather", input: %{location: "SF"}}
          ]},
          %{role: "user", content: [
            %{type: "tool_result", tool_use_id: "toolu_123", content: "72°F and sunny"}
          ]}
        ],
        max_tokens: 1000,
        temperature: 0.7
      }
  """

  alias ReqLLM.ToolCall

  require Logger

  @document_file_metadata_keys [:title, :context, :citations]

  @doc """
  Encode context and model to Anthropic Messages API format.
  """
  @spec encode_request(ReqLLM.Context.t(), LLMDB.Model.t() | map()) :: map()
  def encode_request(context, model) do
    %{
      model: extract_model_name(model)
    }
    |> add_messages(context.messages)
    |> add_tools(Map.get(context, :tools, []))
    |> filter_nil_values()
  end

  defp extract_model_name(%{model: model_name}), do: model_name
  defp extract_model_name(model) when is_binary(model), do: model
  defp extract_model_name(_), do: "unknown"

  defp add_messages(request, messages) do
    {system_messages, non_system_messages} =
      Enum.split_with(messages, fn %ReqLLM.Message{role: role} -> role == :system end)

    request =
      case encode_system_messages(system_messages) do
        nil ->
          request

        encoded_system ->
          Map.put(request, :system, encoded_system)
      end

    encoded_messages =
      non_system_messages
      |> Enum.map(&encode_message/1)
      |> merge_consecutive_tool_results()

    Map.put(request, :messages, encoded_messages)
  end

  defp merge_consecutive_tool_results(messages) do
    messages
    |> Enum.reduce([], fn msg, acc ->
      case {acc, msg} do
        {[%{role: "user", content: prev_content} = prev | rest],
         %{role: "user", content: curr_content}}
        when is_list(prev_content) and is_list(curr_content) ->
          if all_tool_results?(prev_content) and all_tool_results?(curr_content) do
            [%{prev | content: prev_content ++ curr_content} | rest]
          else
            [msg | acc]
          end

        _ ->
          [msg | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp all_tool_results?(content) when is_list(content) do
    Enum.all?(content, fn
      %{type: "tool_result"} -> true
      _ -> false
    end)
  end

  # Replay the signed blocks in order only while the decoded message fields match.
  defp encode_message(%ReqLLM.Message{
         role: :assistant,
         content: content,
         reasoning_details: reasoning_details,
         tool_calls: tool_calls,
         metadata: %{
           anthropic_content_blocks: [_ | _] = blocks,
           anthropic_content_snapshot: %{
             content: content,
             reasoning_details: reasoning_details,
             tool_calls: tool_calls
           }
         }
       }) do
    %{role: "assistant", content: blocks}
  end

  defp encode_message(%ReqLLM.Message{
         role: :assistant,
         tool_calls: tool_calls,
         content: content,
         reasoning_details: reasoning_details
       })
       when is_list(tool_calls) and tool_calls != [] do
    thinking_blocks = encode_reasoning_details(reasoning_details)

    text_blocks =
      if thinking_blocks == [],
        do: encode_content(content),
        else: encode_non_thinking_content(content)

    tool_blocks = Enum.map(tool_calls, &encode_tool_call_to_tool_use/1)

    %{
      role: "assistant",
      content: combine_all_content_blocks(thinking_blocks, text_blocks, tool_blocks)
    }
  end

  defp encode_message(%ReqLLM.Message{
         role: :assistant,
         content: content,
         reasoning_details: reasoning_details
       })
       when is_list(reasoning_details) and reasoning_details != [] do
    thinking_blocks = encode_reasoning_details(reasoning_details)
    content_blocks = encode_non_thinking_content(content)

    %{
      role: "assistant",
      content: combine_all_content_blocks(thinking_blocks, content_blocks, [])
    }
  end

  defp encode_message(%ReqLLM.Message{role: :tool, tool_call_id: id, metadata: metadata} = msg) do
    tool_result_block =
      %{
        type: "tool_result",
        tool_use_id: id,
        content: encode_tool_result_content(msg)
      }

    tool_result_block =
      if metadata[:is_error],
        do: Map.put(tool_result_block, :is_error, true),
        else: tool_result_block

    %{
      role: "user",
      content: [tool_result_block]
    }
  end

  defp encode_message(%ReqLLM.Message{role: role, content: content}) do
    %{
      role: to_string(role),
      content: encode_content(content)
    }
  end

  defp encode_system_messages(messages) do
    messages
    |> Enum.map(&encode_system_message/1)
    |> Enum.reject(&(&1 == []))
    |> List.flatten()
    |> normalize_system_content()
  end

  defp encode_system_message(%ReqLLM.Message{content: content}) when is_binary(content) do
    if String.trim(content) == "" do
      []
    else
      [%{type: "text", text: content}]
    end
  end

  defp encode_system_message(%ReqLLM.Message{content: content}) when is_list(content) do
    content
    |> Enum.map(&encode_content_part/1)
    |> Enum.reject(&blank_system_content_block?/1)
  end

  defp encode_system_message(_message), do: []

  defp blank_system_content_block?(nil), do: true

  defp blank_system_content_block?(%{type: "text", text: text}) when is_binary(text) do
    String.trim(text) == ""
  end

  defp blank_system_content_block?(_block), do: false

  defp normalize_system_content([]), do: nil
  # Collapse a lone plain text block to a bare string — but only when it carries
  # nothing else (e.g. no explicit `cache_control`), so an explicit cache
  # breakpoint on a single system block is preserved.
  defp normalize_system_content([%{type: "text", text: text} = block])
       when map_size(block) == 2,
       do: text

  defp normalize_system_content(blocks), do: blocks

  # Simple text content
  defp encode_content(content) when is_binary(content), do: content

  # Multi-part content
  defp encode_content(content) when is_list(content) do
    content_blocks =
      content
      |> Enum.map(&encode_content_part/1)
      |> Enum.reject(&is_nil/1)

    case content_blocks do
      [] -> ""
      [%{type: "text", text: text} = block] when map_size(block) == 2 -> text
      blocks -> blocks
    end
  end

  # Encodes a content part, then applies any explicit Anthropic cache breakpoint
  # declared via `ContentPart` metadata. This lets callers place multiple
  # `cache_control` breakpoints with PER-BLOCK TTLs — e.g. a 1-hour system block
  # followed by a 5-minute one — which the single `anthropic_prompt_cache_ttl`
  # option cannot express. See the Anthropic prompt-caching "explicit cache
  # breakpoints" docs. Declare it as
  # `ContentPart.text(text, %{cache_control: %{type: "ephemeral", ttl: "1h"}})`.
  defp encode_content_part(%ReqLLM.Message.ContentPart{metadata: metadata} = part) do
    case do_encode_content_part(part) do
      block when is_map(block) -> maybe_put_cache_control(block, metadata)
      other -> other
    end
  end

  defp encode_content_part(_), do: nil

  defp encode_non_thinking_content(content) when is_list(content) do
    content
    |> Enum.reject(&thinking_content_part?/1)
    |> encode_content()
  end

  defp encode_non_thinking_content(content), do: encode_content(content)

  defp thinking_content_part?(%ReqLLM.Message.ContentPart{type: :thinking}), do: true
  defp thinking_content_part?(_part), do: false

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{type: :text, text: ""}), do: nil

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{type: :text, text: text}) do
    %{type: "text", text: text}
  end

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{
         type: :thinking,
         metadata: %{"redacted" => true, "data" => data}
       })
       when is_binary(data) do
    %{type: "redacted_thinking", data: data}
  end

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{
         type: :thinking,
         metadata: %{redacted: true, data: data}
       })
       when is_binary(data) do
    %{type: "redacted_thinking", data: data}
  end

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{
         type: :thinking,
         text: text,
         metadata: metadata
       }) do
    %{type: "thinking", thinking: text || ""}
    |> maybe_put_signature(metadata)
  end

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{
         type: :image,
         data: data,
         media_type: media_type
       }) do
    base64 = Base.encode64(data)

    %{
      type: "image",
      source: %{
        type: "base64",
        media_type: media_type,
        data: base64
      }
    }
  end

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{type: :image_url, url: url}) do
    %{
      type: "image",
      source: %{
        type: "url",
        url: url
      }
    }
  end

  defp do_encode_content_part(
         %ReqLLM.Message.ContentPart{
           type: :file,
           file_id: legacy_file_id,
           media_type: media_type,
           metadata: metadata
         } = part
       )
       when is_binary(legacy_file_id) and legacy_file_id != "" do
    file_id = provider_file_id(part, :anthropic, legacy_file_id)

    %{
      type: file_block_type(media_type),
      source: %{
        type: "file",
        file_id: file_id
      }
    }
    |> maybe_add_document_file_metadata(metadata)
  end

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{
         type: :file,
         data: data,
         media_type: media_type,
         filename: _filename
       })
       when is_binary(data) do
    base64 = Base.encode64(data)

    %{
      type: "document",
      source: %{
        type: "base64",
        media_type: media_type,
        data: base64
      }
    }
  end

  # Provider-owned blocks (`server_tool_use`, `tool_search_tool_result`) go back
  # exactly as they came — the API checks the replayed assistant turn against
  # what it produced, and with extended thinking on it rejects a turn that
  # lost them. Blocks another provider owns have no meaning here.
  defp do_encode_content_part(%ReqLLM.Message.ContentPart{
         type: :provider_block,
         data: block,
         metadata: %{provider: :anthropic}
       })
       when is_map(block),
       do: block

  defp do_encode_content_part(%ReqLLM.Message.ContentPart{type: :provider_block}), do: nil

  defp do_encode_content_part(_), do: nil

  defp provider_file_id(part, provider, legacy_file_id) do
    case ReqLLM.ProviderFileReference.reference_id(part, provider) do
      {:ok, reference_id} -> reference_id
      :error -> legacy_file_id
    end
  end

  # Honors an explicit cache breakpoint declared in ContentPart metadata as
  # `%{cache_control: %{type: "ephemeral"}}` (or with `"ttl" => "1h"`). Accepts
  # atom or string `cache_control` keys; leaves the block untouched when absent.
  defp maybe_put_cache_control(block, %{cache_control: cache_control})
       when is_map(cache_control),
       do: Map.put(block, :cache_control, cache_control)

  defp maybe_put_cache_control(block, %{"cache_control" => cache_control})
       when is_map(cache_control),
       do: Map.put(block, :cache_control, cache_control)

  defp maybe_put_cache_control(block, _metadata), do: block

  defp maybe_put_signature(block, %{signature: signature}) when is_binary(signature),
    do: Map.put(block, :signature, signature)

  defp maybe_put_signature(block, %{"signature" => signature}) when is_binary(signature),
    do: Map.put(block, :signature, signature)

  defp maybe_put_signature(block, _metadata), do: block

  defp file_block_type(media_type) when is_binary(media_type) do
    if String.starts_with?(media_type, "image/"), do: "image", else: "document"
  end

  defp file_block_type(_media_type), do: "document"

  defp maybe_add_document_file_metadata(%{type: "document"} = block, metadata)
       when is_map(metadata) do
    Enum.reduce(@document_file_metadata_keys, block, fn key, acc ->
      value = Map.get(metadata, key) || Map.get(metadata, Atom.to_string(key))

      if is_nil(value) do
        acc
      else
        Map.put(acc, key, value)
      end
    end)
  end

  defp maybe_add_document_file_metadata(block, _metadata), do: block

  defp encode_tool_call_to_tool_use(%ToolCall{id: id, function: %{name: name, arguments: args}}) do
    %{type: "tool_use", id: id, name: name, input: decode_tool_arguments(args)}
  end

  defp encode_tool_call_to_tool_use(%{id: id, name: name, arguments: args}) do
    %{type: "tool_use", id: id, name: name, input: decode_tool_arguments(args)}
  end

  defp encode_tool_call_to_tool_use(%{"id" => id, "name" => name, "arguments" => args}) do
    %{type: "tool_use", id: id, name: name, input: decode_tool_arguments(args)}
  end

  defp decode_tool_arguments(args) when is_binary(args) do
    case ReqLLM.JSON.decode(args) do
      {:ok, map} -> map
      {:error, _} -> %{}
    end
  end

  defp decode_tool_arguments(args) when is_map(args), do: args
  defp decode_tool_arguments(nil), do: %{}

  defp combine_all_content_blocks(thinking_blocks, text_blocks, tool_blocks)
       when is_list(text_blocks) do
    thinking_blocks ++ text_blocks ++ tool_blocks
  end

  defp combine_all_content_blocks(thinking_blocks, "", tool_blocks) do
    thinking_blocks ++ tool_blocks
  end

  defp combine_all_content_blocks(thinking_blocks, text_string, tool_blocks)
       when is_binary(text_string) do
    thinking_blocks ++ [%{type: "text", text: text_string}] ++ tool_blocks
  end

  defp encode_reasoning_details(nil), do: []
  defp encode_reasoning_details([]), do: []

  defp encode_reasoning_details(details) when is_list(details) do
    details
    |> Enum.sort_by(& &1.index)
    |> Enum.flat_map(&encode_single_reasoning_detail/1)
  end

  defp encode_single_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: :anthropic, encrypted?: true} = detail
       ) do
    case redacted_reasoning_data(detail) do
      nil -> encode_anthropic_thinking_detail(detail)
      data -> [%{type: "redacted_thinking", data: data}]
    end
  end

  defp encode_single_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: :anthropic} = detail
       ) do
    encode_anthropic_thinking_detail(detail)
  end

  defp encode_single_reasoning_detail(%ReqLLM.Message.ReasoningDetails{provider: provider}) do
    Logger.debug("Skipping non-Anthropic reasoning detail from provider: #{inspect(provider)}")
    []
  end

  defp encode_single_reasoning_detail(_), do: []

  defp encode_anthropic_thinking_detail(detail) do
    block = %{type: "thinking", thinking: detail.text || ""}
    block = if detail.signature, do: Map.put(block, :signature, detail.signature), else: block
    [block]
  end

  defp redacted_reasoning_data(%ReqLLM.Message.ReasoningDetails{provider_data: provider_data})
       when is_map(provider_data) do
    Map.get(provider_data, :data) || Map.get(provider_data, "data")
  end

  defp redacted_reasoning_data(_detail), do: nil

  defp encode_tool_result_content(%ReqLLM.Message{content: content} = msg) do
    output = ReqLLM.ToolResult.output_from_message(msg)

    cond do
      content != [] -> encode_content(content)
      output != nil -> encode_tool_output(output)
      true -> ""
    end
  end

  defp encode_tool_output(output) when is_binary(output), do: output

  defp encode_tool_output(output) when is_map(output) or is_list(output),
    do: Jason.encode!(output)

  defp encode_tool_output(output), do: to_string(output)

  defp add_tools(request, []), do: request

  defp add_tools(request, tools) when is_list(tools) do
    Map.put(request, :tools, encode_tools(tools))
  end

  defp encode_tools(tools) do
    Enum.map(tools, &encode_tool/1)
  end

  defp encode_tool(tool) do
    # Convert from ReqLLM tool to Anthropic format
    openai_schema = ReqLLM.Schema.to_openai_format(tool)

    %{
      name: openai_schema["function"]["name"],
      description: openai_schema["function"]["description"],
      input_schema: openai_schema["function"]["parameters"]
    }
  end

  defp filter_nil_values(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end

defmodule ReqLLM.Providers.Google.MessageEncoding do
  @moduledoc false

  alias ReqLLM.Providers.Google.ModelCapabilities
  alias ReqLLM.Providers.Google.ToolHistory

  import ReqLLM.Provider.Utils,
    only: [maybe_put: 3]

  require Logger

  @spec encode_context_messages_for_gemini(ReqLLM.Context.t(), String.t()) :: [map()]
  def encode_context_messages_for_gemini(%ReqLLM.Context{} = ctx, model_name) do
    normalized_context = normalize_context_video_urls(ctx)

    encoded =
      ReqLLM.Provider.Defaults.encode_context_to_openai_format(normalized_context, model_name,
        include_metadata?: true
      )

    encoded
    |> Map.get(:messages, [])
    |> preserve_tool_call_metadata_in_messages(normalized_context)
    |> preserve_text_thought_signatures_in_messages(normalized_context)
    |> preserve_provider_file_metadata_in_messages(normalized_context)
    |> attach_verified_tool_history(ctx, model_name)
  end

  defp attach_verified_tool_history(messages, context, model_name) do
    if ModelCapabilities.gemini_3_or_later?(model_name) do
      Enum.zip_with(messages, context.messages, fn encoded, original ->
        maybe_put(encoded, :google_tool_history, ToolHistory.parts(original))
      end)
    else
      messages
    end
  end

  defp preserve_text_thought_signatures_in_messages(messages, context) do
    Enum.zip_with(messages, context.messages, fn message, original ->
      signatures =
        for %{type: :text, metadata: metadata} <- List.wrap(original.content) do
          Map.get(metadata, :thought_signature) || Map.get(metadata, "thought_signature")
        end

      if Enum.any?(signatures, &(is_binary(&1) and &1 != "")) do
        content =
          case message.content do
            text when is_binary(text) -> [%{type: "text", text: text}]
            parts -> parts
          end

        {content, _} =
          Enum.map_reduce(content, signatures, fn
            %{type: "text"} = part, [signature | rest] ->
              part =
                if is_binary(signature) and signature != "",
                  do: Map.put(part, :thought_signature, signature),
                  else: part

              {part, rest}

            part, rest ->
              {part, rest}
          end)

        %{message | content: content}
      else
        message
      end
    end)
  end

  defp preserve_provider_file_metadata_in_messages(messages, %ReqLLM.Context{
         messages: context_messages
       }) do
    owned_files =
      context_messages
      |> Enum.flat_map(fn message -> List.wrap(message.content) end)
      |> Enum.reduce(%{}, fn part, acc ->
        case ReqLLM.ProviderFileReference.reference_id(part, :google) do
          {:ok, reference_id} ->
            Map.put(acc, reference_id, %{media_type: part.media_type})

          :error ->
            acc
        end
      end)

    Enum.map(messages, &preserve_message_provider_files(&1, owned_files))
  end

  defp preserve_message_provider_files(message, owned_files) when map_size(owned_files) == 0,
    do: message

  defp preserve_message_provider_files(%{content: content} = message, owned_files)
       when is_list(content) do
    %{message | content: Enum.map(content, &preserve_provider_file(&1, owned_files))}
  end

  defp preserve_message_provider_files(message, _owned_files), do: message

  defp preserve_provider_file(%{type: "file", file: %{file_id: file_id}} = part, owned_files) do
    case Map.get(owned_files, file_id) do
      nil -> part
      metadata -> Map.put(part, :req_llm_provider_file, metadata)
    end
  end

  defp preserve_provider_file(part, _owned_files), do: part

  defp preserve_tool_call_metadata_in_messages(messages, %ReqLLM.Context{
         messages: context_messages
       }) do
    metadata_by_id =
      context_messages
      |> Enum.flat_map(fn
        %ReqLLM.Message{tool_calls: tool_calls} when is_list(tool_calls) -> tool_calls
        _ -> []
      end)
      |> Enum.reduce(%{}, fn tool_call, acc ->
        metadata = ReqLLM.ToolCall.metadata(tool_call)

        case {tool_call_id(tool_call), metadata} do
          {id, metadata} when is_binary(id) and id != "" and map_size(metadata) > 0 ->
            Map.put(acc, id, metadata)

          _ ->
            acc
        end
      end)

    Enum.map(messages, &preserve_message_tool_call_metadata(&1, metadata_by_id))
  end

  defp preserve_message_tool_call_metadata(message, metadata_by_id)
       when map_size(metadata_by_id) == 0,
       do: message

  defp preserve_message_tool_call_metadata(%{tool_calls: tool_calls} = message, metadata_by_id)
       when is_list(tool_calls) do
    %{
      message
      | tool_calls: Enum.map(tool_calls, &preserve_tool_call_metadata(&1, metadata_by_id))
    }
  end

  defp preserve_message_tool_call_metadata(
         %{"tool_calls" => tool_calls} = message,
         metadata_by_id
       )
       when is_list(tool_calls) do
    %{
      message
      | "tool_calls" => Enum.map(tool_calls, &preserve_tool_call_metadata(&1, metadata_by_id))
    }
  end

  defp preserve_message_tool_call_metadata(message, _metadata_by_id), do: message

  defp preserve_tool_call_metadata(tool_call, metadata_by_id) do
    case Map.get(metadata_by_id, tool_call_id(tool_call)) do
      metadata when is_map(metadata) and map_size(metadata) > 0 ->
        put_tool_call_metadata(tool_call, metadata)

      _ ->
        tool_call
    end
  end

  defp put_tool_call_metadata(%{"function" => function} = tool_call, metadata)
       when is_map(function) do
    %{tool_call | "function" => Map.put(function, "metadata", metadata)}
  end

  defp put_tool_call_metadata(%{function: function} = tool_call, metadata)
       when is_map(function) do
    %{tool_call | function: Map.put(function, :metadata, metadata)}
  end

  defp put_tool_call_metadata(tool_call, _metadata), do: tool_call

  defp tool_call_id(%ReqLLM.ToolCall{id: id}), do: id
  defp tool_call_id(%{"id" => id}), do: id
  defp tool_call_id(%{id: id}), do: id
  defp tool_call_id(_), do: nil

  # Split messages into system instruction and contents for Google Gemini
  @spec split_messages_for_gemini([map()], String.t() | LLMDB.Model.t(), boolean()) ::
          {map() | nil, [map()]}
  def split_messages_for_gemini(messages, model, replay_function_history? \\ false) do
    {system_msgs, chat_msgs} =
      Enum.split_with(messages, fn message ->
        case message do
          %{role: :system} -> true
          %{"role" => "system"} -> true
          %{"role" => :system} -> true
          %{role: "system"} -> true
          _ -> false
        end
      end)

    system_instruction =
      case system_msgs do
        [] ->
          nil

        system_messages ->
          combined_text =
            system_messages
            |> Enum.map_join("\n\n", &extract_text_content/1)

          %{parts: [%{text: combined_text}]}
      end

    contents = convert_messages_to_gemini(chat_msgs, model, replay_function_history?)

    {system_instruction, contents}
  end

  defp convert_messages_to_gemini(messages, model, replay_function_history?) do
    {contents, _call_ids} =
      Enum.map_reduce(sort_tool_results_by_call_order(messages), MapSet.new(), fn message,
                                                                                  call_ids ->
        convert_message_with_tool_history(message, model, replay_function_history?, call_ids)
      end)

    merge_consecutive_roles(contents)
  end

  defp sort_tool_results_by_call_order(messages) do
    messages
    |> Enum.chunk_by(&tool_result_message?/1)
    |> Enum.map_reduce(%{}, fn
      [first | _] = group, call_order ->
        if tool_result_message?(first) do
          {Enum.sort_by(group, &Map.get(call_order, tool_result_call_id(&1))), %{}}
        else
          order =
            group
            |> List.last()
            |> message_tool_calls()
            |> Enum.with_index(fn call, index -> {tool_call_id(call), index} end)
            |> Map.new()

          {group, order}
        end
    end)
    |> elem(0)
    |> List.flatten()
  end

  defp message_tool_calls(%{tool_calls: calls}) when is_list(calls), do: calls
  defp message_tool_calls(%{"tool_calls" => calls}) when is_list(calls), do: calls
  defp message_tool_calls(_), do: []

  defp tool_result_call_id(%{tool_call_id: id}), do: id
  defp tool_result_call_id(%{"tool_call_id" => id}), do: id

  defp convert_message_with_tool_history(
         %{role: "assistant", google_tool_history: [_ | _] = parts} = message,
         model,
         replay_function_history?,
         _call_ids
       ) do
    if replay_function_history? or ToolHistory.server_tools?(parts) do
      call_ids = for %{"functionCall" => %{"id" => id}} <- parts, into: MapSet.new(), do: id
      {%{role: "model", parts: parts}, call_ids}
    else
      {convert_single_message_to_gemini(message, model), MapSet.new()}
    end
  end

  defp convert_message_with_tool_history(
         %{role: "tool", tool_call_id: id} = message,
         model,
         _replay_function_history?,
         call_ids
       ) do
    native_id = if MapSet.member?(call_ids, id), do: id
    {convert_single_message_to_gemini(message, model, native_id), call_ids}
  end

  defp convert_message_with_tool_history(message, model, _replay_function_history?, _call_ids) do
    {convert_single_message_to_gemini(message, model), MapSet.new()}
  end

  defp convert_single_message_to_gemini(message, model, native_id \\ nil) do
    raw_role =
      case message do
        %{role: role} -> role
        %{"role" => role} -> role
        _ -> "user"
      end

    role =
      case raw_role do
        :user -> "user"
        "user" -> "user"
        :assistant -> "model"
        "assistant" -> "model"
        :tool -> "user"
        "tool" -> "user"
        :system -> "user"
        "system" -> "user"
        other when is_binary(other) -> other
        other -> to_string(other)
      end

    raw_content =
      case message do
        %{content: content} -> content
        %{"content" => content} -> content
        _ -> ""
      end

    thought_parts = encode_reasoning_details_for_gemini(message)

    tool_result? = tool_result_message?(message)

    nest_multimodal? =
      tool_result? and multimodal_tool_result?(raw_content) and
        ModelCapabilities.gemini_3_or_later?(model)

    content_parts =
      cond do
        nest_multimodal? ->
          []

        tool_result? and is_list(raw_content) ->
          raw_content
          |> Enum.filter(&multimodal_part?/1)
          |> Enum.map(&convert_content_part/1)

        tool_result? ->
          []

        raw_content == "" and role == "model" and
            (match?(%{tool_calls: [_ | _]}, message) or
               match?(%{"tool_calls" => [_ | _]}, message)) ->
          []

        is_binary(raw_content) ->
          [%{text: raw_content}]

        is_list(raw_content) ->
          Enum.map(raw_content, &convert_content_part/1)

        true ->
          []
      end

    tool_call_parts =
      case message do
        %{"tool_calls" => tool_calls} when is_list(tool_calls) ->
          Enum.map(tool_calls, &convert_tool_call_to_function_call/1)

        %{tool_calls: tool_calls} when is_list(tool_calls) ->
          Enum.map(tool_calls, &convert_tool_call_to_function_call/1)

        _ ->
          []
      end

    tool_result_parts =
      if tool_result? do
        [build_tool_result_part(message, raw_content, nest_multimodal?, native_id)]
      else
        []
      end

    parts = thought_parts ++ content_parts ++ tool_call_parts ++ tool_result_parts

    %{role: role, parts: parts}
  end

  defp tool_result_message?(%{tool_call_id: _, role: "tool"}), do: true
  defp tool_result_message?(%{tool_call_id: _, role: :tool}), do: true
  defp tool_result_message?(%{"tool_call_id" => _, "role" => "tool"}), do: true
  defp tool_result_message?(_), do: false

  defp multimodal_tool_result?(content) when is_list(content) do
    Enum.any?(content, &multimodal_part?/1)
  end

  defp multimodal_tool_result?(_), do: false

  defp multimodal_part?(%ReqLLM.Message.ContentPart{type: type})
       when type in [:file, :image, :image_url, :video_url],
       do: true

  defp multimodal_part?(%{type: type})
       when type in [:file, :image, :image_url, :video_url],
       do: true

  defp multimodal_part?(%{type: type})
       when type in ["file", "image", "image_url", "video_url"],
       do: true

  defp multimodal_part?(%{"type" => type})
       when type in ["file", "image", "image_url", "video_url"],
       do: true

  defp multimodal_part?(_), do: false

  # Gemini requires that consecutive messages with the same role are merged
  # into a single entry. This is critical for parallel tool calls: N separate
  # tool result messages (all mapped to role "user") must become one entry
  # with N functionResponse parts.
  #
  # However, even though functionResponse parts are mapped to role "user",
  # a text user message immediately following a message with functionResponse
  # parts should not be merged together. functionResponse user messages should
  # contain only functionResponse parts.
  defp merge_consecutive_roles([]), do: []

  defp merge_consecutive_roles(entries) do
    entries
    |> Enum.chunk_by(&{&1.role, has_function_response_parts?(&1)})
    |> Enum.map(&merge_role_group/1)
  end

  defp merge_role_group([entry]), do: entry

  defp merge_role_group([first | _rest] = entries) do
    %{first | parts: Enum.flat_map(entries, & &1.parts)}
  end

  defp has_function_response_parts?(entry) do
    Enum.any?(entry.parts, &match?(%{functionResponse: _}, &1))
  end

  defp encode_reasoning_details_for_gemini(message) do
    reasoning_details =
      case message do
        %{reasoning_details: details} when is_list(details) and details != [] -> details
        %{"reasoning_details" => details} when is_list(details) and details != [] -> details
        _ -> nil
      end

    case reasoning_details do
      nil ->
        []

      details ->
        details
        |> Enum.sort_by(& &1.index)
        |> Enum.flat_map(&encode_single_google_reasoning_detail/1)
    end
  end

  defp encode_single_google_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: :google} = detail
       ) do
    part = %{text: detail.text || "", thought: true}
    part = if detail.signature, do: Map.put(part, :thoughtSignature, detail.signature), else: part
    [part]
  end

  defp encode_single_google_reasoning_detail(%ReqLLM.Message.ReasoningDetails{provider: provider}) do
    Logger.debug(
      "Skipping non-Google reasoning detail from provider: #{inspect(provider)} in Google request"
    )

    []
  end

  defp encode_single_google_reasoning_detail(_), do: []

  # Gemini 3 models require thoughtSignature on functionCall parts in conversation
  # history. When proxying through OpenAI-compatible format (which has no concept of
  # thought_signatures), the signatures are lost during round-trip conversion.
  # Inject Google's recommended dummy value for history originating from non-Gemini
  # sources. Real signatures are preferred when available (see thought_signature option).
  # See: https://ai.google.dev/gemini-api/docs/thought-signatures
  @thought_sig_dummy Base.encode64("skip_thought_signature_validator")

  defp convert_tool_call_to_function_call(
         %ReqLLM.ToolCall{
           type: "function",
           function: %{name: name, arguments: args}
         } = tool_call
       ) do
    %{
      functionCall: %{name: name, args: Jason.decode!(args)},
      thoughtSignature: tool_call_thought_signature(tool_call)
    }
  end

  defp convert_tool_call_to_function_call(
         %{
           "type" => "function",
           "function" => %{"name" => name, "arguments" => args}
         } = tool_call
       ) do
    %{
      functionCall: %{name: name, args: Jason.decode!(args)},
      thoughtSignature: tool_call_thought_signature(tool_call)
    }
  end

  defp convert_tool_call_to_function_call(
         %{
           type: "function",
           function: %{name: name, arguments: args}
         } = tool_call
       ) do
    %{
      functionCall: %{name: name, args: Jason.decode!(args)},
      thoughtSignature: tool_call_thought_signature(tool_call)
    }
  end

  defp convert_tool_call_to_function_call(_), do: nil

  defp tool_call_thought_signature(tool_call) do
    metadata = ReqLLM.ToolCall.metadata(tool_call)

    Map.get(metadata, :thought_signature) ||
      Map.get(metadata, "thought_signature") ||
      Map.get(tool_call, :thought_signature) ||
      Map.get(tool_call, "thought_signature") ||
      @thought_sig_dummy
  end

  defp extract_content_text(content) when is_binary(content), do: content

  defp extract_content_text(parts) when is_list(parts) do
    parts
    |> Enum.map_join("", fn
      %{"type" => "text", "text" => text} -> text
      %{type: :text, text: text} -> text
      %{type: "text", text: text} -> text
      text when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp extract_content_text(_), do: ""

  defp build_tool_result_part(message, raw_content, nest_multimodal?, native_id) do
    media_parts =
      if nest_multimodal? do
        raw_content
        |> Enum.filter(&multimodal_part?/1)
        |> Enum.map(&convert_content_part/1)
      end

    result =
      %{name: tool_result_name(message), response: tool_result_response(message, raw_content)}
      |> maybe_put(:id, native_id)
      |> maybe_put(:parts, media_parts)

    %{functionResponse: result}
  end

  defp tool_result_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp tool_result_name(%{"name" => name}) when is_binary(name) and name != "", do: name
  defp tool_result_name(_), do: "unknown"

  defp tool_result_response(message, raw_content) do
    output = ReqLLM.ToolResult.output_from_message(message)

    cond do
      ReqLLM.ToolResult.explicit_content?(message) ->
        %{content: extract_content_text(raw_content)}

      is_map(output) or is_list(output) ->
        output

      is_binary(output) ->
        %{content: output}

      output != nil ->
        %{content: to_string(output)}

      true ->
        %{content: extract_content_text(raw_content)}
    end
  end

  # Extract text content from a message for system instruction
  defp extract_text_content(%{content: content}) when is_binary(content), do: content
  defp extract_text_content(%{"content" => content}) when is_binary(content), do: content

  defp extract_text_content(%{content: parts}) when is_list(parts) do
    extract_parts_text(parts)
  end

  defp extract_text_content(%{"content" => parts}) when is_list(parts) do
    extract_parts_text(parts)
  end

  defp extract_text_content(content) when is_binary(content), do: content
  defp extract_text_content(_), do: ""

  defp extract_parts_text(parts) do
    parts
    |> Enum.map_join("", fn
      %{type: :text, content: text} -> text
      %{"type" => "text", "text" => text} -> text
      %{text: text} -> text
      %{"text" => text} -> text
      text when is_binary(text) -> text
      part -> to_string(part)
    end)
  end

  defp normalize_context_video_urls(%ReqLLM.Context{messages: messages} = context) do
    %{
      context
      | messages: Enum.map(messages, &normalize_message_video_urls/1)
    }
  end

  defp normalize_message_video_urls(%ReqLLM.Message{content: content} = message)
       when is_list(content) do
    %{
      message
      | content: Enum.map(content, &normalize_content_part_video_url/1)
    }
  end

  defp normalize_message_video_urls(message), do: message

  defp normalize_content_part_video_url(%ReqLLM.Message.ContentPart{
         type: :video_url,
         url: url,
         media_type: media_type,
         metadata: metadata
       }) do
    part = ReqLLM.Message.ContentPart.image_url(url, metadata)

    if is_binary(media_type) and media_type != "" do
      %{part | media_type: media_type}
    else
      part
    end
  end

  defp normalize_content_part_video_url(part), do: part

  defp convert_content_part(%{type: type} = part)
       when type in ["image_url", "video_url", :image_url, :video_url] do
    case content_part_url(part) do
      url when is_binary(url) ->
        convert_url_content_part(part, url)

      _ ->
        %{text: inspect(part)}
    end
  end

  defp convert_content_part(%{"type" => type} = part)
       when type in ["image_url", "video_url"] do
    case content_part_url(part) do
      url when is_binary(url) ->
        convert_url_content_part(part, url)

      _ ->
        %{text: inspect(part)}
    end
  end

  defp convert_content_part(%{
         type: "file",
         file: %{file_id: reference_id},
         req_llm_provider_file: metadata
       }) do
    build_file_data(metadata, reference_id)
  end

  # Most specific patterns first (file, image, etc.) - for ContentPart structs
  defp convert_content_part(%{type: :file} = part) do
    case ReqLLM.ProviderFileReference.reference_id(part, :google) do
      {:ok, reference_id} -> build_file_data(part, reference_id)
      :error -> convert_legacy_file_content_part(part)
    end
  end

  # Specific text patterns
  defp convert_content_part(%{text: text, thought_signature: signature})
       when is_binary(signature) and signature != "",
       do: %{text: text, thoughtSignature: signature}

  defp convert_content_part(%{type: :text, content: text}), do: %{text: text}
  defp convert_content_part(%{"type" => "text", "text" => text}), do: %{text: text}

  # Generic catch-all patterns (must come after specific patterns)
  defp convert_content_part(%{text: text}) when is_binary(text), do: %{text: text}
  defp convert_content_part(%{"text" => text}) when is_binary(text), do: %{text: text}
  defp convert_content_part(text) when is_binary(text), do: %{text: text}

  defp convert_content_part(part), do: %{text: to_string(part)}

  defp convert_legacy_file_content_part(%{data: data, media_type: media_type})
       when is_binary(data) do
    encoded_data = Base.encode64(data)

    %{
      inline_data: %{
        mime_type: media_type,
        data: encoded_data
      }
    }
  end

  defp convert_legacy_file_content_part(part), do: %{text: to_string(part)}

  defp convert_url_content_part(part, url) do
    cond do
      String.starts_with?(url, "data:") ->
        case String.split(url, ",", parts: 2) do
          [header, base64_data] ->
            mime_type =
              case Regex.run(~r/data:([^;]+)/, header) do
                [_, type] -> type
                _ -> "image/jpeg"
              end

            %{
              inline_data: %{
                mime_type: mime_type,
                data: base64_data
              }
            }

          _ ->
            %{text: "[Malformed data URI]"}
        end

      String.starts_with?(url, "http://") or String.starts_with?(url, "https://") ->
        build_file_data(part, url)

      String.starts_with?(url, "gs://") ->
        build_file_data(part, url)

      true ->
        %{text: "[Unsupported URL scheme: #{String.slice(url, 0, 20)}...]"}
    end
  end

  # Builds a fileData map, omitting mimeType when it cannot be reliably inferred.
  # YouTube and other extensionless URLs need mimeType omitted so Gemini can infer it.
  defp build_file_data(part, url) do
    mime_type = get_mime_type_from_part(part, url)

    file_data = %{fileUri: url}

    file_data =
      case mime_type do
        nil -> file_data
        "application/octet-stream" -> file_data
        known -> Map.put(file_data, :mimeType, known)
      end

    %{fileData: file_data}
  end

  # Helper to extract mime type from part metadata or infer from URL extension
  defp get_mime_type_from_part(part, url) do
    # Try metadata first (if passed through from ContentPart)
    case part do
      %{media_type: type} when is_binary(type) and type != "" -> type
      %{"media_type" => type} when is_binary(type) and type != "" -> type
      %{image_url: %{media_type: type}} when is_binary(type) and type != "" -> type
      %{"image_url" => %{"media_type" => type}} when is_binary(type) and type != "" -> type
      %{video_url: %{media_type: type}} when is_binary(type) and type != "" -> type
      %{"video_url" => %{"media_type" => type}} when is_binary(type) and type != "" -> type
      _ -> infer_mime_type_from_url(url)
    end
  end

  defp content_part_url(part) do
    part[:url] || part["url"] ||
      nested_url(part[:image_url] || part["image_url"]) ||
      nested_url(part[:video_url] || part["video_url"])
  end

  defp nested_url(%{url: url}) when is_binary(url), do: url
  defp nested_url(%{"url" => url}) when is_binary(url), do: url
  defp nested_url(_), do: nil

  defp infer_mime_type_from_url(url) do
    # Strip query params and get extension
    path = url |> URI.parse() |> Map.get(:path, "") |> to_string()

    case Path.extname(path) |> String.downcase() do
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".png" -> "image/png"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      ".pdf" -> "application/pdf"
      ".mp3" -> "audio/mpeg"
      ".mp4" -> "video/mp4"
      ".m4a" -> "audio/mp4"
      ".wav" -> "audio/wav"
      _ -> nil
    end
  end
end

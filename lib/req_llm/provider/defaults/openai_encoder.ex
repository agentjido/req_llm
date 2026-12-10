defmodule ReqLLM.Provider.Defaults.OpenAIEncoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  @spec default_encode_body(Req.Request.t()) :: Req.Request.t()
  def default_encode_body(request) do
    body = default_build_body(request)

    encode_body_from_map(request, body)
  end

  @spec default_build_body(Req.Request.t()) :: map()
  def default_build_body(request) do
    case request.options[:operation] do
      :embedding ->
        encode_embedding_body(request)

      _ ->
        encode_chat_body(request)
    end
  end

  @spec encode_body_from_map(Req.Request.t(), map()) :: Req.Request.t()
  def encode_body_from_map(request, body) do
    request
    |> Req.Request.put_header("content-type", "application/json")
    |> put_in([Access.key!(:options), :json], ReqLLM.Schema.apply_property_ordering(body))
  rescue
    error ->
      reraise error, __STACKTRACE__
  end

  @spec encode_context_to_openai_format(ReqLLM.Context.t(), String.t()) :: map()
  def encode_context_to_openai_format(context, model_name) do
    encode_context_to_openai_format(context, model_name, [])
  end

  @spec encode_context_to_openai_format(ReqLLM.Context.t(), String.t(), keyword()) :: map()
  def encode_context_to_openai_format(%ReqLLM.Context{} = context, _model_name, opts) do
    messages = ReqLLM.Context.to_list(context)

    %{
      messages: encode_openai_messages(messages, opts)
    }
  end

  defp encode_openai_messages(messages, opts) do
    Enum.map(messages, &encode_openai_message(&1, opts))
  end

  defp encode_openai_message(
         %ReqLLM.Message{
           role: r,
           content: c,
           tool_calls: tc,
           tool_call_id: tcid,
           name: name,
           reasoning_details: rd,
           metadata: metadata
         },
         opts
       ) do
    {reasoning_content, content_without_thinking} = extract_reasoning_content(c)

    base_message = %{
      role: to_string(r),
      content: encode_openai_content(content_without_thinking)
    }

    base_message
    |> maybe_add_field(:tool_calls, encode_openai_tool_calls(tc))
    |> maybe_add_field(:tool_call_id, tcid)
    |> maybe_add_field(:name, name)
    |> maybe_add_assistant_reasoning(r, reasoning_content)
    |> maybe_add_reasoning_details(rd, Keyword.get(opts, :encode_reasoning_details?, false))
    |> maybe_add_metadata(metadata, Keyword.get(opts, :include_metadata?, false))
  end

  defp maybe_add_metadata(message, metadata, true),
    do: maybe_add_field(message, :metadata, metadata)

  defp maybe_add_metadata(message, _metadata, false), do: message

  # Extract thinking content parts and return {reasoning_content_string, content_without_thinking_parts}
  defp extract_reasoning_content(nil), do: {nil, nil}
  defp extract_reasoning_content(content) when is_binary(content), do: {nil, content}

  defp extract_reasoning_content(content) when is_list(content) do
    {thinking_parts, rest} =
      Enum.split_with(content, fn
        %ReqLLM.Message.ContentPart{type: :thinking} -> true
        _ -> false
      end)

    reasoning_content =
      thinking_parts
      |> Enum.map_join("", fn %ReqLLM.Message.ContentPart{text: text} -> text end)

    if reasoning_content == "" do
      {nil, content}
    else
      {reasoning_content, rest}
    end
  end

  defp maybe_add_field(message, _key, nil), do: message
  defp maybe_add_field(message, _key, []), do: message
  defp maybe_add_field(message, _key, %{} = value) when map_size(value) == 0, do: message
  defp maybe_add_field(message, key, value), do: Map.put(message, key, value)

  defp maybe_add_reasoning_details(message, nil, _encode?), do: message
  defp maybe_add_reasoning_details(message, [], _encode?), do: message

  defp maybe_add_reasoning_details(message, details, true) when is_list(details) do
    encoded_details =
      details
      |> Enum.map(&encode_reasoning_detail_for_openai/1)
      |> Enum.reject(&is_nil/1)

    maybe_add_field(message, :reasoning_details, encoded_details)
  end

  defp maybe_add_reasoning_details(message, details, false) when is_list(details) do
    maybe_add_field(message, :reasoning_details, details)
  end

  defp maybe_add_reasoning_details(message, _details, _encode?), do: message

  defp encode_reasoning_detail_for_openai(%ReqLLM.Message.ReasoningDetails{} = detail) do
    ReqLLM.Message.ReasoningDetails.to_openai_compatible(detail)
  end

  defp encode_reasoning_detail_for_openai(_detail), do: nil

  defp maybe_add_assistant_reasoning(message, :assistant, reasoning_content) do
    maybe_add_field(message, :reasoning_content, reasoning_content)
  end

  defp maybe_add_assistant_reasoning(message, _, _), do: message

  defp encode_openai_tool_calls(nil), do: nil
  defp encode_openai_tool_calls([]), do: []

  defp encode_openai_tool_calls(tool_calls) when is_list(tool_calls),
    do: Enum.map(tool_calls, &encode_openai_tool_call/1)

  defp encode_openai_tool_call(%ReqLLM.ToolCall{id: id, type: type, function: function}) do
    %{
      id: id,
      type: type,
      function: %{
        name: function.name,
        arguments: function.arguments
      }
    }
  end

  defp encode_openai_tool_call(tool_call), do: tool_call

  defp encode_openai_content(content) when is_binary(content), do: content

  defp encode_openai_content(content) when is_list(content) do
    content
    |> Enum.map(&encode_openai_content_part/1)
    |> normalize_encoded_content()
  end

  # Normalize encoded content parts: reject nils, flatten single text blocks,
  # and collapse empty arrays to "" (vLLM/strict OpenAI rejects "content": []).
  defp normalize_encoded_content(content) do
    filtered = Enum.reject(content, &is_nil/1)

    case filtered do
      [] ->
        ""

      [%{type: "text", text: text} = block] ->
        if map_size(block) == 2, do: text, else: [block]

      _ ->
        filtered
    end
  end

  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{
         type: :text,
         text: text,
         metadata: metadata
       }) do
    %{type: "text", text: text}
    |> merge_content_metadata(metadata)
  end

  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{
         type: :image,
         data: data,
         media_type: media_type,
         metadata: metadata
       }) do
    base64 = Base.encode64(data)

    image_url =
      %{url: "data:#{media_type};base64,#{base64}"}
      |> maybe_put_image_detail(metadata)

    %{
      type: "image_url",
      image_url: image_url
    }
    |> merge_content_metadata(metadata)
  end

  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{
         type: :image_url,
         url: url,
         media_type: media_type,
         metadata: metadata
       }) do
    image_url_map = %{url: url}

    image_url_map =
      if is_binary(media_type) and media_type != "" do
        Map.put(image_url_map, :media_type, media_type)
      else
        image_url_map
      end

    image_url_map = maybe_put_image_detail(image_url_map, metadata)

    %{
      type: "image_url",
      image_url: image_url_map
    }
    |> merge_content_metadata(metadata)
  end

  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{type: :video_url}) do
    raise ReqLLM.Error.Invalid.Message.exception(
            reason: "Video URLs are not supported for this provider."
          )
  end

  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{
         type: :file,
         file_id: file_id,
         metadata: metadata
       })
       when is_binary(file_id) and file_id != "" do
    %{
      type: "file",
      file: %{file_id: file_id}
    }
    |> merge_content_metadata(metadata)
  end

  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{
         type: :file,
         data: data,
         media_type: media_type,
         metadata: metadata
       })
       when is_binary(data) do
    # Encode file as image_url data URI (OpenAI format supports various media types this way)
    base64 = Base.encode64(data)

    %{
      type: "image_url",
      image_url: %{
        url: "data:#{media_type};base64,#{base64}"
      }
    }
    |> merge_content_metadata(metadata)
  end

  # Thinking content is extracted to the top-level reasoning_content field
  # for assistant messages on OpenAI-compatible providers that support it.
  defp encode_openai_content_part(%ReqLLM.Message.ContentPart{type: :thinking}), do: nil

  defp encode_openai_content_part(_), do: nil

  defp maybe_put_image_detail(image_url, %{detail: detail}) when not is_nil(detail),
    do: Map.put(image_url, :detail, detail)

  defp maybe_put_image_detail(image_url, %{"detail" => detail}) when not is_nil(detail),
    do: Map.put(image_url, :detail, detail)

  defp maybe_put_image_detail(image_url, _metadata), do: image_url

  @passthrough_metadata_keys [
    :cache_control,
    "cache_control",
    :prompt_cache_breakpoint,
    "prompt_cache_breakpoint"
  ]

  defp merge_content_metadata(base, metadata) when is_map(metadata) and map_size(metadata) > 0 do
    passthrough =
      metadata
      |> Map.take(@passthrough_metadata_keys)
      |> Map.new(fn
        {"cache_control", v} -> {:cache_control, v}
        {"prompt_cache_breakpoint", v} -> {:prompt_cache_breakpoint, v}
        {k, v} -> {k, v}
      end)

    Map.merge(base, passthrough)
  end

  defp merge_content_metadata(base, _), do: base

  @image_mimes ~w(image/jpeg image/png image/gif image/webp)

  @spec validate_image_only_attachments(ReqLLM.Context.t()) :: :ok | {:error, String.t()}
  def validate_image_only_attachments(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

    non_image_parts =
      messages
      |> Enum.flat_map(fn msg -> msg.content || [] end)
      |> Enum.filter(fn part ->
        part.type == :file and part.media_type not in @image_mimes
      end)

    case non_image_parts do
      [] ->
        :ok

      parts ->
        mimes = parts |> Enum.map(& &1.media_type) |> Enum.uniq() |> Enum.join(", ")

        {:error,
         "This provider only supports image attachments (JPEG, PNG, GIF, WebP). " <>
           "Found unsupported file types: #{mimes}. " <>
           "Consider using Anthropic or Google for document support."}
    end
  end

  def validate_image_only_attachments(_), do: :ok

  def build_openai_chat_body(request), do: encode_chat_body(request)

  defp encode_chat_body(request) do
    context_data =
      case request.options[:context] do
        %ReqLLM.Context{} = ctx ->
          model_name = request.options[:model]
          encode_context_to_openai_format(ctx, model_name, encode_reasoning_details?: true)

        _ ->
          %{messages: request.options[:messages] || []}
      end

    model_name = request.options[:model]

    body =
      %{model: model_name}
      |> Map.merge(context_data)
      |> add_basic_options(request.options)
      |> maybe_put(:stream, request.options[:stream])
      |> then(fn body ->
        if request.options[:stream],
          do: Map.put(body, :stream_options, %{include_usage: true}),
          else: body
      end)
      |> maybe_put(:max_tokens, request.options[:max_tokens])

    body =
      case request.options[:tools] do
        tools when is_list(tools) and tools != [] ->
          body = Map.put(body, :tools, Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :openai)))

          case request.options[:tool_choice] do
            nil -> body
            choice -> Map.put(body, :tool_choice, choice)
          end

        _ ->
          body
      end

    provider_opts = request.options[:provider_options] || []
    response_format = request.options[:response_format] || provider_opts[:response_format]

    case response_format do
      format when is_map(format) ->
        ReqLLM.Providers.OpenAI.AdapterHelpers.add_response_format(body, response_format: format)

      _other ->
        body
    end
  end

  defp encode_embedding_body(request) do
    input = request.options[:text]
    provider_opts = request.options[:provider_options] || []

    %{
      model: request.options[:model],
      input: input
    }
    |> maybe_put(:user, request.options[:user])
    |> maybe_put(:dimensions, provider_opts[:dimensions] || request.options[:dimensions])
    |> maybe_put(:encoding_format, provider_opts[:encoding_format])
  end

  defp add_basic_options(body, request_options) do
    body_options = [
      :temperature,
      :top_p,
      :top_k,
      :frequency_penalty,
      :presence_penalty,
      :user,
      :seed,
      :stop
    ]

    Enum.reduce(body_options, body, fn key, acc ->
      maybe_put(acc, key, request_options[key])
    end)
  end
end

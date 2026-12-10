defmodule ReqLLM.Provider.Defaults.OpenAIDecoder do
  @moduledoc false

  alias ReqLLM.Provider.Defaults.OpenAIUsage
  alias ReqLLM.Provider.Defaults.ResponseBuilder

  @spec decode_response_body_openai_format(map(), LLMDB.Model.t()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def decode_response_body_openai_format(data, model) when is_map(data) do
    with {:ok, reduction} <- ResponseBuilder.from_buffered(data, model, []) do
      ResponseBuilder.to_response(reduction, [])
    end
  end

  @doc false
  @spec buffered_output(map(), LLMDB.Model.t()) :: {[ReqLLM.StreamChunk.t()], map()}
  def buffered_output(data, model) when is_map(data) do
    id = Map.get(data, "id", "unknown")
    model_name = Map.get(data, "model", model.id || "unknown")
    choices = Map.get(data, "choices", [])
    usage = OpenAIUsage.parse_openai_usage(Map.get(data, "usage"), choices)
    first_choice = Enum.at(choices, 0, %{})

    finish_reason = parse_openai_finish_reason(Map.get(first_choice, "finish_reason"))

    {content_chunks, raw_message} =
      case first_choice do
        %{"message" => message} -> {decode_openai_message(message), message}
        %{"delta" => delta} -> {decode_openai_delta(delta), delta}
        _ -> {[], %{}}
      end

    chunks = content_chunks ++ openai_reasoning_details_chunks(raw_message, model.provider)

    logprobs = get_in(first_choice, ["logprobs", "content"])

    provider_meta =
      data
      |> Map.drop(["id", "model", "choices", "usage"])
      |> then(fn meta ->
        if is_nil(logprobs), do: meta, else: Map.put(meta, :logprobs, logprobs)
      end)
      |> then(fn meta ->
        case normalize_openai_annotations(raw_message["annotations"]) do
          [] -> meta
          annotations -> Map.put(meta, "annotations", annotations)
        end
      end)

    metadata = %{
      response_id: id,
      response_model: model_name,
      usage: usage,
      finish_reason: finish_reason,
      provider_meta: provider_meta
    }

    {chunks, metadata}
  end

  @spec default_decode_stream_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def default_decode_stream_event(%{data: %{"error" => %{"message" => msg}}}, _model)
      when is_binary(msg) do
    [ReqLLM.StreamChunk.meta(%{finish_reason: :error, error: msg, terminal?: true})]
  end

  def default_decode_stream_event(%{data: %{"error" => msg}}, _model) when is_binary(msg) do
    [ReqLLM.StreamChunk.meta(%{finish_reason: :error, error: msg, terminal?: true})]
  end

  def default_decode_stream_event(%{data: data}, model) when is_map(data) do
    # 0. Carry the provider response id on the finish and usage metadata so the
    #    streamed response keeps it instead of a generated one. Content deltas
    #    stay unchanged; the stream server merges metadata across chunks.
    response_id_meta =
      case Map.get(data, "id") do
        id when is_binary(id) and id != "" -> %{response_id: id}
        _ -> %{}
      end

    # 1. Handle choices (content + finish_reason + reasoning_details)
    choices_chunks =
      case Map.get(data, "choices") do
        choices when is_list(choices) ->
          Enum.flat_map(choices, fn choice ->
            # Extract content from delta (handle nil delta gracefully)
            delta = Map.get(choice, "delta") || %{}
            content_chunks = decode_openai_delta(delta)

            # Extract reasoning_details from delta (for Gemini via OpenRouter)
            # These contain encrypted thought signatures required for tool call round-trips
            reasoning_details_chunks =
              case delta do
                %{"reasoning_details" => details} when is_list(details) and details != [] ->
                  reasoning_details = decode_openai_reasoning_details(details, model.provider)
                  [ReqLLM.StreamChunk.meta(%{reasoning_details: reasoning_details})]

                _ ->
                  []
              end

            # Extract logprobs per token from this chunk
            logprobs_chunks =
              case get_in(choice, ["logprobs", "content"]) do
                tokens when is_list(tokens) and tokens != [] ->
                  [ReqLLM.StreamChunk.meta(%{logprobs: tokens})]

                _ ->
                  []
              end

            annotation_chunks = decode_openai_annotations(delta)

            # Extract finish_reason
            finish_reason = Map.get(choice, "finish_reason")

            if finish_reason do
              normalized_reason = parse_openai_finish_reason(finish_reason)

              meta_chunk =
                ReqLLM.StreamChunk.meta(
                  Map.put(response_id_meta, :finish_reason, normalized_reason)
                )

              content_chunks ++
                reasoning_details_chunks ++ logprobs_chunks ++ annotation_chunks ++ [meta_chunk]
            else
              content_chunks ++ reasoning_details_chunks ++ logprobs_chunks ++ annotation_chunks
            end
          end)

        _ ->
          []
      end

    # 2. Handle usage
    usage_chunks =
      case Map.get(data, "usage") do
        usage when is_map(usage) ->
          # Check if this is a final usage chunk (empty choices) to mark terminal
          is_final = match?(%{"choices" => []}, data)
          normalized_usage = OpenAIUsage.parse_openai_usage(usage)
          meta = Map.merge(response_id_meta, %{usage: normalized_usage, model: model.id})
          meta = if is_final, do: Map.put(meta, :terminal?, true), else: meta

          [ReqLLM.StreamChunk.meta(meta)]

        _ ->
          []
      end

    choices_chunks ++ usage_chunks
  end

  # Handle terminal [DONE] event
  def default_decode_stream_event(%{data: "[DONE]"}, _model) do
    [ReqLLM.StreamChunk.meta(%{terminal?: true})]
  end

  def default_decode_stream_event(_, _model), do: []

  @spec normalize_openai_annotations(term()) :: [map()]
  def normalize_openai_annotations(annotations) when is_list(annotations) do
    annotations
    |> Enum.filter(&is_map/1)
    |> Enum.map(&normalize_openai_annotation/1)
  end

  def normalize_openai_annotations(_), do: []

  defp normalize_openai_annotation(%{"type" => "url_citation", "url_citation" => %{} = inner}) do
    Map.put(inner, "type", "url_citation")
  end

  defp normalize_openai_annotation(annotation), do: annotation

  defp decode_openai_annotations(msg_or_delta) when is_map(msg_or_delta) do
    case normalize_openai_annotations(msg_or_delta["annotations"]) do
      [] ->
        []

      annotations ->
        [ReqLLM.StreamChunk.meta(%{annotations: annotations})]
    end
  end

  defp decode_openai_message(message) when is_map(message) do
    content_chunks = decode_openai_content(message)
    reasoning_chunks = decode_openai_reasoning(message)
    image_chunks = decode_openai_images(message)
    tool_call_chunks = decode_openai_tool_calls(message)
    content_chunks ++ reasoning_chunks ++ image_chunks ++ tool_call_chunks
  end

  defp decode_openai_message(_), do: []

  defp decode_openai_content(%{"content" => content}) when is_binary(content) and content != "" do
    [ReqLLM.StreamChunk.text(content)]
  end

  defp decode_openai_content(%{"content" => content}) when is_list(content) do
    content
    |> Enum.map(&decode_openai_content_part/1)
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_content(%{"audio" => %{"transcript" => transcript}})
       when is_binary(transcript) and transcript != "" do
    [ReqLLM.StreamChunk.text(transcript)]
  end

  defp decode_openai_content(_), do: []

  defp decode_openai_reasoning(%{"reasoning" => reasoning})
       when is_binary(reasoning) and reasoning != "" do
    [ReqLLM.StreamChunk.thinking(reasoning)]
  end

  defp decode_openai_reasoning(%{"reasoning_content" => reasoning})
       when is_binary(reasoning) and reasoning != "" do
    [ReqLLM.StreamChunk.thinking(reasoning)]
  end

  defp decode_openai_reasoning(_), do: []

  defp decode_openai_tool_calls(%{"tool_calls" => tool_calls}) when is_list(tool_calls) do
    tool_calls
    |> Enum.map(&decode_openai_tool_call/1)
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_tool_calls(_), do: []

  defp decode_openai_images(%{"images" => images}) when is_list(images) do
    Enum.flat_map(images, &decode_openai_content_part/1)
  end

  defp decode_openai_images(_), do: []

  defp openai_reasoning_details_chunks(%{"reasoning_details" => details}, provider)
       when is_list(details) and details != [] do
    case decode_openai_reasoning_details(details, provider) do
      [] -> []
      normalized_details -> [ReqLLM.StreamChunk.meta(%{reasoning_details: normalized_details})]
    end
  end

  defp openai_reasoning_details_chunks(_raw_message, _provider), do: []

  defp decode_openai_reasoning_details(details, provider) when is_list(details) do
    details
    |> Enum.with_index()
    |> Enum.map(&decode_openai_reasoning_detail(&1, provider))
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_reasoning_detail(
         {%ReqLLM.Message.ReasoningDetails{} = detail, _fallback_index},
         _provider
       ) do
    detail
  end

  defp decode_openai_reasoning_detail({raw, fallback_index}, provider) when is_map(raw) do
    ReqLLM.Message.ReasoningDetails.from_openai_compatible(raw, provider, fallback_index)
  end

  defp decode_openai_reasoning_detail(_detail, _provider), do: nil

  defp decode_openai_content_part(%{"type" => "text", "text" => text}) do
    [ReqLLM.StreamChunk.text(text)]
  end

  defp decode_openai_content_part(%{"type" => "thinking", "thinking" => thinking}) do
    decode_openai_thinking_content(thinking)
  end

  defp decode_openai_content_part(%{
         "type" => "image_url",
         "image_url" => %{"url" => url} = image_url
       })
       when is_binary(url) do
    metadata = Map.delete(image_url, "url")
    decode_openai_image_url(url, metadata)
  end

  defp decode_openai_content_part(%{"type" => "image_url", "image_url" => url})
       when is_binary(url) do
    decode_openai_image_url(url, %{})
  end

  defp decode_openai_content_part(_), do: []

  defp decode_openai_image_url(url, metadata) do
    content_part =
      case decode_image_data_uri(url) do
        {:ok, data, media_type} ->
          ReqLLM.Message.ContentPart.image(data, media_type, metadata)

        :error ->
          ReqLLM.Message.ContentPart.image_url(url, metadata)
      end

    [ReqLLM.StreamChunk.content_part(content_part)]
  end

  defp decode_image_data_uri("data:" <> data_uri) do
    with [media_type, encoded] when media_type != "" <-
           String.split(data_uri, ";base64,", parts: 2),
         {:ok, data} <- decode_base64_image(encoded) do
      {:ok, data, media_type}
    else
      _ -> :error
    end
  end

  defp decode_image_data_uri(_url), do: :error

  defp decode_base64_image(encoded) do
    case Base.decode64(encoded, ignore: :whitespace) do
      :error -> Base.decode64(encoded, padding: false, ignore: :whitespace)
      decoded -> decoded
    end
  end

  defp decode_openai_thinking_content(thinking) when is_binary(thinking) do
    [ReqLLM.StreamChunk.thinking(thinking)]
  end

  defp decode_openai_thinking_content(thinking) when is_list(thinking) do
    thinking
    |> Enum.flat_map(&decode_openai_thinking_part/1)
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_thinking_content(_), do: []

  defp decode_openai_thinking_part(%{"type" => "text", "text" => text})
       when is_binary(text) and text != "" do
    [ReqLLM.StreamChunk.thinking(text)]
  end

  defp decode_openai_thinking_part(%{"text" => text}) when is_binary(text) and text != "" do
    [ReqLLM.StreamChunk.thinking(text)]
  end

  defp decode_openai_thinking_part(text) when is_binary(text) and text != "" do
    [ReqLLM.StreamChunk.thinking(text)]
  end

  defp decode_openai_thinking_part(_), do: []

  defp decode_openai_tool_call(%{
         "id" => id,
         "type" => "function",
         "function" => %{"name" => name, "arguments" => args_json}
       }) do
    build_openai_tool_call_chunk(name, args_json, %{id: id})
  end

  # Mistral API omits "type" field - add it and delegate
  defp decode_openai_tool_call(
         %{"id" => _, "function" => %{"name" => _, "arguments" => _}} = call
       ) do
    decode_openai_tool_call(Map.put(call, "type", "function"))
  end

  defp decode_openai_tool_call(_), do: nil

  defp decode_openai_delta(delta) when is_map(delta) do
    content_chunks = decode_openai_content(delta)
    reasoning_chunks = decode_openai_reasoning(delta)
    image_chunks = decode_openai_images(delta)
    tool_call_chunks = decode_openai_tool_call_deltas(delta)

    content_chunks ++ reasoning_chunks ++ image_chunks ++ tool_call_chunks
  end

  defp decode_openai_delta(_), do: []

  defp decode_openai_tool_call_deltas(%{"tool_calls" => tool_calls}) when is_list(tool_calls) do
    tool_calls
    |> Enum.map(&decode_openai_tool_call_delta/1)
    |> Enum.reject(&is_nil/1)
  end

  defp decode_openai_tool_call_deltas(_), do: []

  # Handle complete tool call delta with all fields
  defp decode_openai_tool_call_delta(%{
         "id" => id,
         "type" => "function",
         "index" => index,
         "function" => %{"name" => name, "arguments" => args_json}
       })
       when is_binary(name) do
    build_openai_tool_call_chunk(name, args_json, %{id: id, index: index})
  end

  # Handle tool call delta with only name (arguments may come in later chunks)
  defp decode_openai_tool_call_delta(%{
         "id" => id,
         "type" => "function",
         "index" => index,
         "function" => %{"name" => name}
       })
       when is_binary(name) do
    ReqLLM.StreamChunk.tool_call(name, %{}, %{
      id: id,
      index: index,
      expects_arg_fragments: true
    })
  end

  # Mistral API omits "type" field - add it and delegate (must come before partial handlers)
  defp decode_openai_tool_call_delta(
         %{"id" => _, "function" => %{"name" => _, "arguments" => _}} = call
       )
       when not is_map_key(call, "type") do
    decode_openai_tool_call_delta(Map.put(call, "type", "function"))
  end

  # Handle partial argument chunks by storing them as metadata
  defp decode_openai_tool_call_delta(%{
         "function" => %{"arguments" => args_fragment},
         "index" => index
       }) do
    # Create a meta chunk that carries argument fragments for accumulation
    ReqLLM.StreamChunk.meta(%{
      tool_call_args: %{
        index: index,
        fragment: args_fragment
      }
    })
  end

  # Handle tool call without index field (legacy or non-streaming format)
  defp decode_openai_tool_call_delta(%{
         "id" => id,
         "type" => "function",
         "function" => %{"name" => name, "arguments" => args_json}
       })
       when is_binary(name) do
    build_openai_tool_call_chunk(name, args_json, %{id: id})
  end

  # Handle malformed tool call deltas (some APIs send incomplete structures)
  defp decode_openai_tool_call_delta(%{"type" => "function", "function" => %{"name" => nil}}) do
    nil
  end

  defp decode_openai_tool_call_delta(%{"type" => "function", "function" => %{}}) do
    nil
  end

  defp decode_openai_tool_call_delta(_), do: nil

  defp build_openai_tool_call_chunk(name, args_json, metadata) do
    case Jason.decode(args_json || "{}") do
      {:ok, decoded_args} ->
        {arguments, extra_metadata} = normalize_tool_call_arguments(decoded_args, args_json)
        ReqLLM.StreamChunk.tool_call(name, arguments, Map.merge(metadata, extra_metadata))

      {:error, _reason} ->
        ReqLLM.StreamChunk.tool_call(
          name,
          %{},
          Map.merge(metadata, %{
            invalid_arguments: true,
            raw_arguments: args_json,
            unparseable_arguments: true
          })
        )
    end
  end

  defp normalize_tool_call_arguments(arguments, _raw_arguments) when is_map(arguments) do
    {arguments, %{}}
  end

  defp normalize_tool_call_arguments(arguments, raw_arguments) do
    {%{},
     %{
       invalid_arguments: true,
       raw_arguments: raw_arguments,
       decoded_arguments: arguments
     }}
  end

  defp parse_openai_finish_reason("stop"), do: :stop
  defp parse_openai_finish_reason("length"), do: :length
  defp parse_openai_finish_reason("tool_calls"), do: :tool_calls
  defp parse_openai_finish_reason("content_filter"), do: :content_filter
  defp parse_openai_finish_reason("max_tokens"), do: :length
  defp parse_openai_finish_reason("max_output_tokens"), do: :length
  defp parse_openai_finish_reason(reason) when is_binary(reason), do: :error
  defp parse_openai_finish_reason(_), do: nil
end

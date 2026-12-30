defmodule ReqLLM.Telemetry.Payload do
  @moduledoc false

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.RerankResponse
  alias ReqLLM.Response
  alias ReqLLM.Telemetry.Values
  alias ReqLLM.Tool

  @spec summarize_request(atom(), term()) :: map()
  def summarize_request(operation, %Context{} = context)
      when operation in [:chat, :object, :image] do
    context_summary(context)
  end

  def summarize_request(:embedding, input) do
    inputs = List.wrap(input)

    %{
      input_count: length(inputs),
      input_bytes: Enum.reduce(inputs, 0, &(&2 + embedding_input_bytes(&1)))
    }
  end

  def summarize_request(:rerank, input) when is_map(input) do
    documents = List.wrap(Map.get(input, :documents))
    query = to_string(Map.get(input, :query, ""))

    %{
      document_count: length(documents),
      query_bytes: byte_size(query),
      document_bytes: Enum.reduce(documents, 0, &(&2 + byte_size(&1)))
    }
  end

  def summarize_request(:speech, input) when is_map(input) do
    %{
      text_bytes: byte_size(to_string(Map.get(input, :text, ""))),
      voice: Map.get(input, :voice),
      output_format: Map.get(input, :output_format),
      language: Map.get(input, :language)
    }
  end

  def summarize_request(:transcription, input) when is_map(input) do
    %{
      audio_bytes: Map.get(input, :audio_bytes),
      media_type: Map.get(input, :media_type),
      language: Map.get(input, :language)
    }
  end

  def summarize_request(:ocr, input) when is_map(input), do: input

  def summarize_request(_operation, input) when is_binary(input) do
    %{text_bytes: byte_size(input)}
  end

  def summarize_request(_operation, _input), do: %{}

  defp context_summary(%Context{messages: messages}) do
    Enum.reduce(
      messages,
      %{message_count: length(messages), text_bytes: 0, image_part_count: 0, tool_call_count: 0},
      fn
        %Message{} = message, acc ->
          content_acc =
            Enum.reduce(message.content, acc, fn part, inner_acc ->
              case part.type do
                :text ->
                  Map.update!(
                    inner_acc,
                    :text_bytes,
                    &(&1 + byte_size(to_string(part.text || "")))
                  )

                :image ->
                  Map.update!(inner_acc, :image_part_count, &(&1 + 1))

                :image_url ->
                  Map.update!(inner_acc, :image_part_count, &(&1 + 1))

                _ ->
                  inner_acc
              end
            end)

          tool_count = length(message.tool_calls || [])
          Map.update!(content_acc, :tool_call_count, &(&1 + tool_count))

        _, acc ->
          acc
      end
    )
  end

  defp embedding_input_bytes(%ContentPart{text: text}) when is_binary(text), do: byte_size(text)

  defp embedding_input_bytes(%ContentPart{data: data}) when is_binary(data),
    do: byte_size(data)

  defp embedding_input_bytes(%ContentPart{}), do: 0

  defp embedding_input_bytes(parts) when is_list(parts) do
    if Enum.any?(parts, &is_struct(&1, ContentPart)) do
      Enum.reduce(parts, 0, &(&2 + embedding_input_bytes(&1)))
    else
      byte_size(to_string(parts))
    end
  end

  defp embedding_input_bytes(input), do: byte_size(to_string(input))

  @spec request_payload(atom(), term(), ReqLLM.Telemetry.payload_mode()) :: term()
  def request_payload(_operation, _request_input, :none), do: nil

  def request_payload(operation, %Context{} = context, :raw)
      when operation in [:chat, :object, :image] do
    sanitize_context(context)
  end

  def request_payload(:embedding, input, :raw) do
    %{input: input |> List.wrap() |> sanitize_generic_payload()}
  end

  def request_payload(:rerank, input, :raw) when is_map(input) do
    %{
      query: Map.get(input, :query),
      documents: List.wrap(Map.get(input, :documents))
    }
  end

  def request_payload(:speech, input, :raw) when is_map(input) do
    input
    |> Map.take([:text, :voice, :output_format, :language])
  end

  def request_payload(:transcription, input, :raw) when is_map(input) do
    input
    |> Map.take([:audio_bytes, :media_type, :language])
  end

  def request_payload(:ocr, input, :raw) when is_map(input), do: input

  def request_payload(_operation, input, :raw), do: sanitize_generic_payload(input)

  @spec response_payload(atom(), term(), ReqLLM.Telemetry.payload_mode()) :: term()
  def response_payload(_operation, _response, :none), do: nil

  def response_payload(operation, %Req.Response{body: body}, :raw) do
    response_payload(operation, body, :raw)
  end

  def response_payload(_operation, %Response{} = response, :raw) do
    sanitize_response(response)
  end

  def response_payload(:transcription, %ReqLLM.Transcription.Result{} = result, :raw) do
    %{
      text: result.text,
      segments: result.segments,
      language: result.language,
      duration_in_seconds: result.duration_in_seconds
    }
  end

  def response_payload(:speech, %ReqLLM.Speech.Result{} = result, :raw) do
    %{
      audio_bytes: byte_size(result.audio),
      media_type: result.media_type,
      format: result.format,
      duration_in_seconds: result.duration_in_seconds
    }
  end

  def response_payload(:speech, audio, :raw) when is_binary(audio) do
    %{audio_bytes: byte_size(audio)}
  end

  def response_payload(:embedding, body, :raw) when is_map(body) do
    %{
      vector_count: embedding_vector_count(body),
      dimensions: embedding_dimensions(body)
    }
  end

  def response_payload(:transcription, body, :raw) when is_map(body) do
    summarize_transcription_map(body)
  end

  def response_payload(_operation, body, :raw), do: sanitize_generic_payload(body)

  defp sanitize_context(%Context{messages: messages, tools: tools}) do
    %{
      messages: Enum.map(messages, &sanitize_message/1),
      tools: Enum.map(List.wrap(tools), &sanitize_tool/1)
    }
  end

  defp sanitize_context(nil), do: nil

  defp sanitize_response(%Response{} = response) do
    %{
      id: response.id,
      model: response.model,
      context: sanitize_context(response.context),
      message: sanitize_message(response.message),
      object: response.object,
      stream?: response.stream?,
      usage: response.usage,
      finish_reason: response.finish_reason,
      provider_meta:
        response.provider_meta |> Response.MediaCapture.strip() |> sanitize_generic_payload(),
      error: response.error
    }
  end

  defp sanitize_message(nil), do: nil

  defp sanitize_message(%Message{} = message) do
    %{
      role: message.role,
      content: Enum.map(message.content, &sanitize_content_part/1),
      name: message.name,
      tool_call_id: message.tool_call_id,
      tool_calls: message.tool_calls,
      metadata: sanitize_generic_payload(message.metadata),
      reasoning_details: sanitize_reasoning_details(message.reasoning_details)
    }
  end

  defp sanitize_message(other), do: other

  defp sanitize_tool(%Tool{} = tool) do
    %{
      name: tool.name,
      description: tool.description,
      strict: tool.strict,
      parameter_schema: sanitize_tool_schema(tool.parameter_schema)
    }
  end

  defp sanitize_tool(%{name: name, description: description} = tool) do
    %{
      name: name,
      description: description,
      strict: Map.get(tool, :strict, false),
      parameter_schema:
        sanitize_tool_schema(Map.get(tool, :parameter_schema) || Map.get(tool, :input_schema))
    }
  end

  defp sanitize_tool(tool), do: tool

  defp sanitize_tool_schema(schema) when is_struct(schema) do
    schema
    |> Map.from_struct()
    |> sanitize_tool_schema()
  end

  defp sanitize_tool_schema(schema) when is_list(schema) do
    if Keyword.keyword?(schema) do
      Map.new(schema, fn {key, value} -> {key, sanitize_tool_schema(value)} end)
    else
      Enum.map(schema, &sanitize_tool_schema/1)
    end
  end

  defp sanitize_tool_schema(schema) when is_map(schema) do
    Map.new(schema, fn {key, value} -> {key, sanitize_tool_schema(value)} end)
  end

  defp sanitize_tool_schema(schema), do: schema

  defp sanitize_generic_payload(%Response{} = response), do: sanitize_response(response)
  defp sanitize_generic_payload(%Context{} = context), do: sanitize_context(context)
  defp sanitize_generic_payload(%Message{} = message), do: sanitize_message(message)
  defp sanitize_generic_payload(%Tool{} = tool), do: sanitize_tool(tool)
  defp sanitize_generic_payload(%ContentPart{} = part), do: sanitize_content_part(part)

  defp sanitize_generic_payload(%Response.MediaCapture{}), do: nil

  defp sanitize_generic_payload(value) when is_struct(value) do
    value
    |> Map.from_struct()
    |> sanitize_generic_payload()
  end

  defp sanitize_generic_payload(value) when is_map(value) do
    type = Map.get(value, :type) || Map.get(value, "type")

    if reasoning_payload?(value, type) do
      sanitize_reasoning(value)
    else
      Map.new(value, fn
        {key, entry} when key in [:reasoning_details, "reasoning_details"] ->
          {key, sanitize_reasoning_details(entry)}

        {key, entry}
        when key in [
               :thinking,
               "thinking",
               :reasoning,
               "reasoning",
               :reasoning_content,
               "reasoning_content"
             ] ->
          {key, sanitize_reasoning_field(entry)}

        {key, entry} ->
          {key, sanitize_generic_payload(entry)}
      end)
    end
  end

  defp sanitize_generic_payload(value) when is_list(value) do
    Enum.map(value, &sanitize_generic_payload/1)
  end

  defp sanitize_generic_payload(value) when is_binary(value) do
    if String.valid?(value) do
      value
    else
      %{bytes: byte_size(value)}
    end
  end

  defp sanitize_generic_payload(value), do: value

  defp reasoning_payload?(value, type) do
    type in [
      :thinking,
      :thinking_delta,
      :reasoning,
      :reasoning_text,
      :summary_text,
      "thinking",
      "thinking_delta",
      "reasoning",
      "reasoning_text",
      "summary_text",
      "reasoning.text",
      "reasoning.summary",
      "reasoning.encrypted"
    ] or Map.get(value, :thought) == true or Map.get(value, "thought") == true
  end

  defp sanitize_reasoning_field(entry), do: sanitize_reasoning(entry)

  defp sanitize_content_part(%ContentPart{type: :thinking} = part),
    do: part |> Map.from_struct() |> sanitize_reasoning()

  defp sanitize_content_part(%{type: :thinking} = part), do: sanitize_reasoning(part)

  defp sanitize_content_part(%ContentPart{type: :provider_block} = part) do
    part |> Map.from_struct() |> sanitize_generic_payload()
  end

  defp sanitize_content_part(%ContentPart{type: :image} = part) do
    %{
      type: :image,
      media_type: part.media_type,
      bytes: binary_size_or_nil(part.data),
      metadata: part.metadata
    }
  end

  defp sanitize_content_part(%ContentPart{type: type, url: url} = part)
       when type in [:image_url, :video_url] and is_binary(url) do
    case data_url_summary(url) do
      {:ok, media_type, bytes} ->
        %{type: type, media_type: media_type, bytes: bytes, metadata: part.metadata}

      :error ->
        part |> Map.from_struct() |> sanitize_generic_payload()
    end
  end

  defp sanitize_content_part(%ContentPart{type: :file} = part) do
    ReqLLM.ProviderFileReference.sanitize_content_part(part)
  end

  defp sanitize_content_part(%{type: :image} = part) when is_map(part) do
    %{
      type: part.type,
      media_type: part[:media_type],
      bytes: binary_size_or_nil(part[:data]),
      metadata: Map.get(part, :metadata, %{})
    }
  end

  defp sanitize_content_part(%{type: :file} = part) when is_map(part) do
    %{
      type: Map.get(part, :type) || Map.get(part, "type"),
      file_id: Map.get(part, :file_id) || Map.get(part, "file_id"),
      filename: Map.get(part, :filename) || Map.get(part, "filename"),
      media_type: Map.get(part, :media_type) || Map.get(part, "media_type"),
      bytes: binary_size_or_nil(Map.get(part, :data) || Map.get(part, "data")),
      metadata: Map.get(part, :metadata) || Map.get(part, "metadata", %{})
    }
  end

  defp sanitize_content_part(part) when is_struct(part) do
    part |> Map.from_struct() |> sanitize_generic_payload()
  end

  defp sanitize_content_part(part), do: sanitize_generic_payload(part)

  # The media type and decoded size of a data URL, without its bytes. URI
  # schemes are case-insensitive, and URL parsers skip leading spaces and
  # control characters.
  defp data_url_summary(url) do
    case Regex.run(~r/\A[\x00-\x20]*data:/i, url, return: :index) do
      [{0, scheme_end}] ->
        case url
             |> binary_part(scheme_end, byte_size(url) - scheme_end)
             |> String.split(",", parts: 2) do
          [meta, data] ->
            [media_type | params] = String.split(meta, ";")
            base64? = Enum.any?(params, &(String.downcase(&1) == "base64"))
            {:ok, blank_to_nil(media_type), data_url_bytes(data, base64?)}

          [_meta] ->
            {:ok, nil, nil}
        end

      nil ->
        :error
    end
  end

  defp data_url_bytes(data, true = _base64?),
    do: div(byte_size(String.trim_trailing(data, "=")) * 3, 4)

  defp data_url_bytes(data, false = _base64?),
    do: byte_size(data) - 2 * length(:binary.matches(data, "%"))

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp binary_size_or_nil(nil), do: nil
  defp binary_size_or_nil(data) when is_binary(data), do: byte_size(data)
  defp binary_size_or_nil(data) when is_list(data), do: IO.iodata_length(data)
  defp binary_size_or_nil(_data), do: nil

  defp sanitize_reasoning_details(nil), do: nil

  defp sanitize_reasoning_details(details) when is_list(details),
    do: Enum.map(details, &sanitize_reasoning/1)

  defp sanitize_reasoning_details(details), do: sanitize_reasoning(details)

  defp sanitize_reasoning(value) when is_struct(value),
    do: value |> Map.from_struct() |> sanitize_reasoning()

  defp sanitize_reasoning(value) when is_map(value) do
    value
    |> Map.take([
      :type,
      :id,
      :provider,
      :format,
      :index,
      :encrypted?,
      "type",
      "id",
      "provider",
      "format",
      "index",
      "encrypted?"
    ])
    |> Map.merge(%{text: nil, redacted?: true, text_bytes: reasoning_text_bytes(value)})
  end

  defp sanitize_reasoning(value),
    do: %{text: nil, redacted?: true, text_bytes: reasoning_text_bytes(value)}

  defp reasoning_text_bytes(value) when is_binary(value), do: byte_size(value)

  defp reasoning_text_bytes(value) when is_struct(value),
    do: value |> Map.from_struct() |> reasoning_text_bytes()

  defp reasoning_text_bytes(value) when is_map(value) do
    direct =
      [:text, :thinking, :reasoning_content, "text", "thinking", "reasoning_content"]
      |> Enum.map(&reasoning_text_bytes(Map.get(value, &1)))
      |> Enum.sum()

    nested =
      [:summary, :content, :provider_data, "summary", "content", "provider_data"]
      |> Enum.map(&reasoning_text_bytes(Map.get(value, &1)))
      |> Enum.sum()

    max(direct, nested)
  end

  defp reasoning_text_bytes(value) when is_list(value),
    do: value |> Enum.map(&reasoning_text_bytes/1) |> Enum.sum()

  defp reasoning_text_bytes(_value), do: 0

  @spec summarize_response(atom(), term()) :: map()
  def summarize_response(operation, %Response{} = response) do
    summary = %{
      text_bytes: byte_size(Response.text(response) || ""),
      thinking_bytes: byte_size(Response.thinking(response) || ""),
      tool_call_count: length(Response.tool_calls(response)),
      image_count: length(Response.images(response)),
      object?: is_map(response.object)
    }

    if operation == :evaluate and is_map(response.object),
      do: Map.put(summary, :answer_count, map_size(response.object)),
      else: summary
  end

  def summarize_response(:embedding, body) when is_map(body) do
    %{
      vector_count: embedding_vector_count(body),
      dimensions: embedding_dimensions(body)
    }
  end

  def summarize_response(:rerank, %RerankResponse{results: results}) do
    %{
      result_count: length(results),
      top_score: results |> List.first() |> then(&if &1, do: &1.relevance_score, else: nil)
    }
  end

  def summarize_response(:transcription, %ReqLLM.Transcription.Result{} = result) do
    %{
      text_bytes: byte_size(result.text || ""),
      segment_count: length(result.segments || []),
      duration_in_seconds: result.duration_in_seconds
    }
  end

  def summarize_response(:transcription, body) when is_map(body) do
    summarize_transcription_map(body)
  end

  def summarize_response(:speech, %ReqLLM.Speech.Result{} = result) do
    %{
      audio_bytes: byte_size(result.audio || <<>>),
      media_type: result.media_type,
      format: result.format,
      duration_in_seconds: result.duration_in_seconds
    }
  end

  def summarize_response(:speech, audio) when is_binary(audio) do
    %{audio_bytes: byte_size(audio)}
  end

  def summarize_response(:ocr, body) when is_map(body) do
    pages = List.wrap(Values.fetch_value(body, :pages))

    %{
      page_count: length(pages),
      text_bytes:
        Enum.reduce(pages, 0, fn page, total ->
          total + byte_size(to_string(Values.fetch_value(page, :markdown) || ""))
        end),
      image_count:
        Enum.reduce(pages, 0, fn page, total ->
          total + length(List.wrap(Values.fetch_value(page, :images)))
        end)
    }
  end

  def summarize_response(_operation, _response), do: %{}

  defp summarize_transcription_map(body) do
    %{
      text_bytes: byte_size(to_string(Values.fetch_value(body, :text) || "")),
      segment_count: length(Values.fetch_value(body, :segments) || []),
      duration_in_seconds:
        Values.fetch_value(body, :duration_in_seconds) || Values.fetch_value(body, :duration) ||
          Values.fetch_value(body, :audio_duration)
    }
  end

  defp embedding_vector_count(%{"data" => data}) when is_list(data), do: length(data)
  defp embedding_vector_count(%{data: data}) when is_list(data), do: length(data)
  defp embedding_vector_count(_), do: nil

  defp embedding_dimensions(%{"data" => [%{"embedding" => embedding} | _]})
       when is_list(embedding) do
    length(embedding)
  end

  defp embedding_dimensions(%{data: [%{embedding: embedding} | _]}) when is_list(embedding) do
    length(embedding)
  end

  defp embedding_dimensions(_), do: nil
end

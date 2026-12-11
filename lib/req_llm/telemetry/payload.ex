defmodule ReqLLM.Telemetry.Payload do
  @moduledoc false

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response
  alias ReqLLM.Telemetry.Summary
  alias ReqLLM.Tool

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

  def response_payload(_operation, _response, :none), do: nil

  def response_payload(operation, %HTTPResponse{body: body}, :raw) do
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
      vector_count: Summary.embedding_vector_count(body),
      dimensions: Summary.embedding_dimensions(body)
    }
  end

  def response_payload(:transcription, body, :raw) when is_map(body) do
    Summary.summarize_transcription_map(body)
  end

  def response_payload(_operation, body, :raw), do: sanitize_generic_payload(body)

  defp sanitize_context(%Context{} = context) do
    %{
      messages: Enum.map(Context.to_list(context), &sanitize_message/1),
      tools: Enum.map(List.wrap(Context.tools(context)), &sanitize_tool/1)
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
      provider_meta: sanitize_generic_payload(response.provider_meta),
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
end

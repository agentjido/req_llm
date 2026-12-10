defmodule ReqLLM.Telemetry.Summary do
  @moduledoc false

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.RerankResponse
  alias ReqLLM.Response

  import ReqLLM.Telemetry.Reasoning, only: [fetch_value: 2]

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

  defp context_summary(%Context{} = context) do
    messages = Context.to_list(context)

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
    pages = List.wrap(fetch_value(body, :pages))

    %{
      page_count: length(pages),
      text_bytes:
        Enum.reduce(pages, 0, fn page, total ->
          total + byte_size(to_string(fetch_value(page, :markdown) || ""))
        end),
      image_count:
        Enum.reduce(pages, 0, fn page, total ->
          total + length(List.wrap(fetch_value(page, :images)))
        end)
    }
  end

  def summarize_response(_operation, _response), do: %{}

  def summarize_transcription_map(body) do
    %{
      text_bytes: byte_size(to_string(fetch_value(body, :text) || "")),
      segment_count: length(fetch_value(body, :segments) || []),
      duration_in_seconds:
        fetch_value(body, :duration_in_seconds) || fetch_value(body, :duration) ||
          fetch_value(body, :audio_duration)
    }
  end

  def embedding_vector_count(%{"data" => data}) when is_list(data), do: length(data)
  def embedding_vector_count(%{data: data}) when is_list(data), do: length(data)
  def embedding_vector_count(_), do: nil

  def embedding_dimensions(%{"data" => [%{"embedding" => embedding} | _]})
      when is_list(embedding) do
    length(embedding)
  end

  def embedding_dimensions(%{data: [%{embedding: embedding} | _]}) when is_list(embedding) do
    length(embedding)
  end

  def embedding_dimensions(_), do: nil
end

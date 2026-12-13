defmodule ReqLLM.Telemetry.PayloadTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Response}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Telemetry.Payload

  test "raw operation summaries omit the original audio and unrelated fields" do
    assert Payload.request_payload(:rerank, %{query: "q", documents: "one", other: 1}, :raw) == %{
             query: "q",
             documents: ["one"]
           }

    assert Payload.request_payload(
             :transcription,
             %{audio: "raw", audio_bytes: 3, language: "fr"},
             :raw
           ) == %{audio_bytes: 3, language: "fr"}

    assert Payload.request_payload(:ocr, %{pages: 2}, :raw) == %{pages: 2}
    assert Payload.response_payload(:speech, "raw", :raw) == %{audio_bytes: 3}
    result = struct(ReqLLM.Speech.Result, audio: "abc", media_type: "audio/mpeg", format: :mp3)

    assert %{audio_bytes: 3, format: :mp3, media_type: "audio/mpeg"} =
             Payload.response_payload(:speech, result, :raw)

    transcript = struct(ReqLLM.Transcription.Result, text: "words", language: "en")

    assert %{text: "words", language: "en"} =
             Payload.response_payload(:transcription, transcript, :raw)
  end

  test "nested contexts and responses hide reasoning text and binary data from raw telemetry" do
    parts = [
      %{type: :thinking, text: "private"},
      %{type: :image, data: ["ab", ["c"]]},
      %{type: :file, file_id: "f", filename: "notes", data: "secret", media_type: "text/plain"},
      ContentPart.image_url("data:,a%20b"),
      ContentPart.image_url("data:invalid"),
      ContentPart.image_url("https://example.org/p")
    ]

    message = %{Context.assistant("a") | content: parts, reasoning_details: "private"}
    context = %Context{messages: [message]}
    response = %Response{id: "one", model: "m", message: message, context: context}
    data = Payload.request_payload(:custom, %{items: [context, response]}, :raw)
    refute inspect(data) =~ "private"
    refute inspect(data) =~ "secret"
    assert [%{messages: [safe]}, %{message: safe}] = data.items

    assert [
             %{redacted?: true, text_bytes: 7},
             %{bytes: 3},
             %{bytes: 6, file_id: "f"},
             %{bytes: 3, media_type: nil},
             %{bytes: nil},
             %{url: "https://example.org/p"}
           ] = safe.content

    assert safe.reasoning_details.redacted?
  end

  test "summaries count UTF-8 bytes and report dimensions without retaining vectors or text" do
    alias ReqLLM.Telemetry.Summary

    assert Summary.summarize_request(:chat, "é") == %{text_bytes: 2}

    assert Summary.summarize_request(:embedding, [ContentPart.text("é"), "two"]) == %{
             input_bytes: 5,
             input_count: 2
           }

    assert Summary.summarize_response(:embedding, %{data: [%{embedding: [0.5, 0.9]}]}) == %{
             vector_count: 1,
             dimensions: 2
           }

    transcript = %ReqLLM.Transcription.Result{
      text: "é",
      segments: [%{text: "é"}],
      duration_in_seconds: 0.3
    }

    assert Summary.summarize_response(:transcription, transcript) == %{
             text_bytes: 2,
             segment_count: 1,
             duration_in_seconds: 0.3
           }

    for {scores, top} <- [{[], nil}, {[0.8, 0.2], 0.8}] do
      response = %ReqLLM.RerankResponse{results: Enum.map(scores, &%{relevance_score: &1})}

      assert Summary.summarize_response(:rerank, response) == %{
               result_count: length(scores),
               top_score: top
             }
    end
  end
end

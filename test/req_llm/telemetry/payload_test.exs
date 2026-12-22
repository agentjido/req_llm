defmodule ReqLLM.Telemetry.PayloadTest do
  use ExUnit.Case, async: false

  alias ReqLLM.{Context, Message, Response}
  alias ReqLLM.Message.ContentPart

  @model %LLMDB.Model{provider: :openai, id: "gpt-4o"}

  def handle_event([:req_llm, :request, phase], _measurements, metadata, test_pid) do
    send(test_pid, {:request_event, phase, metadata.request_id, metadata})
  end

  setup do
    handler_id = "telemetry-payload-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [[:req_llm, :request, :start], [:req_llm, :request, :stop]],
        &__MODULE__.handle_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp run(operation, opts, response) do
    context =
      @model
      |> ReqLLM.Telemetry.new_context(Keyword.put(opts, :telemetry, payloads: :raw),
        operation: operation
      )
      |> ReqLLM.Telemetry.start_request(%{})

    ReqLLM.Telemetry.stop_request(context, response)
    request_id = context.request_id

    assert_receive {:request_event, :start, ^request_id, start_meta}, 1_000
    assert_receive {:request_event, :stop, ^request_id, stop_meta}, 1_000
    {start_meta, stop_meta}
  end

  defp chat_response(message, extra \\ %{}) do
    struct(
      %Response{id: "resp_1", model: "gpt-4o", context: nil, message: message},
      Map.merge(%{finish_reason: :stop}, extra)
    )
  end

  describe "request payloads" do
    test "summarizes a plain text prompt by its byte size" do
      {start_meta, _stop} = run(:chat, [text: "héllo"], chat_response(nil))

      assert start_meta.request_summary == %{text_bytes: 6}
      assert start_meta.request_payload == "héllo"
    end

    test "keeps the query and documents of a rerank request" do
      {start_meta, _stop} =
        run(
          :rerank,
          [query: "capital of France", documents: "Paris is the capital"],
          %ReqLLM.RerankResponse{results: []}
        )

      assert start_meta.request_payload == %{
               query: "capital of France",
               documents: ["Paris is the capital"]
             }
    end

    test "keeps only the audio size, media type and language of a transcription request" do
      {start_meta, _stop} =
        run(
          :transcription,
          [audio_bytes: 2048, media_type: "audio/wav", language: "en", api_key: "secret"],
          %{"text" => ""}
        )

      assert start_meta.request_payload == %{
               audio_bytes: 2048,
               media_type: "audio/wav",
               language: "en"
             }
    end

    test "sanitizes map tools, schema structs and non-keyword schema lists" do
      tool_schema = %{
        type: "object",
        properties: %{
          tags: %{type: "array", items: [%{type: "string"}, %{type: "integer"}]}
        }
      }

      context = %Context{
        messages: [Context.user("hi"), %{role: :user, content: "raw map message"}],
        tools: [
          %{name: "search", description: "Search docs", input_schema: tool_schema},
          %{
            name: "lookup",
            description: "Lookup ids",
            strict: true,
            parameter_schema: URI.parse("https://schema.example/lookup")
          },
          {:opaque, :tool}
        ]
      }

      {start_meta, _stop} = run(:chat, [context: context], chat_response(nil))

      assert start_meta.request_summary.message_count == 2
      assert start_meta.request_summary.text_bytes == 2

      [search, lookup, opaque] = start_meta.request_payload.tools

      assert search == %{
               name: "search",
               description: "Search docs",
               strict: false,
               parameter_schema: tool_schema
             }

      assert lookup.strict == true
      assert lookup.parameter_schema.host == "schema.example"
      refute Map.has_key?(lookup.parameter_schema, :__struct__)
      assert opaque == {:opaque, :tool}

      assert Enum.at(start_meta.request_payload.messages, 1) == %{
               role: :user,
               content: "raw map message"
             }
    end

    test "summarizes data URLs and inline media without leaking their bytes" do
      base64_png = Base.encode64(<<1, 2, 3, 4, 5, 6>>)

      context = %Context{
        messages: [
          %Message{
            role: :user,
            content: [
              ContentPart.image_url("data:image/png;base64," <> base64_png),
              ContentPart.image_url(" DATA:,a%20b"),
              ContentPart.image_url("data:image/png;base64"),
              ContentPart.image_url("https://example.com/cat.png"),
              %ContentPart{type: :video_url, url: "data:video/mp4,abc"}
            ]
          }
        ]
      }

      {start_meta, _stop} = run(:chat, [context: context], chat_response(nil))

      assert start_meta.request_summary.image_part_count == 4
      [message] = start_meta.request_payload.messages
      [png, percent, no_data, remote, video] = message.content

      assert png == %{type: :image_url, media_type: "image/png", bytes: 6, metadata: %{}}
      assert percent == %{type: :image_url, media_type: nil, bytes: 3, metadata: %{}}
      assert no_data == %{type: :image_url, media_type: nil, bytes: nil, metadata: %{}}
      assert remote.url == "https://example.com/cat.png"
      assert remote.type == :image_url
      assert video == %{type: :video_url, media_type: "video/mp4", bytes: 3, metadata: %{}}
      refute inspect(start_meta.request_payload) =~ base64_png
    end

    test "redacts map-based content parts and reasoning details in request messages" do
      message = %Message{
        role: :user,
        content: [
          %{type: :image, data: [<<1, 2>>, <<3>>], media_type: "image/jpeg"},
          %{type: :image, data: %{unexpected: true}},
          %{
            type: :file,
            file_id: "file_1",
            filename: "a.txt",
            media_type: "text/plain",
            data: "hello"
          },
          %{type: :thinking, text: "private chain", id: "th_1"},
          %{"text" => "visible", type: :custom}
        ],
        reasoning_details: %{type: "reasoning.text", text: "hidden reasoning"}
      }

      {start_meta, stop_meta} =
        run(:chat, [context: %Context{messages: [message]}], chat_response(nil))

      assert start_meta.request_summary.image_part_count == 2
      [payload_message] = start_meta.request_payload.messages

      assert [image, opaque_image, file, thinking, custom] =
               payload_message.content

      assert image == %{type: :image, media_type: "image/jpeg", bytes: 3, metadata: %{}}
      assert opaque_image.bytes == nil

      assert file == %{
               type: :file,
               file_id: "file_1",
               filename: "a.txt",
               media_type: "text/plain",
               bytes: 5,
               metadata: %{}
             }

      assert thinking == %{
               type: :thinking,
               id: "th_1",
               text: nil,
               redacted?: true,
               text_bytes: byte_size("private chain")
             }

      assert custom == %{"text" => "visible", type: :custom}

      assert payload_message.reasoning_details == %{
               type: "reasoning.text",
               text: nil,
               redacted?: true,
               text_bytes: byte_size("hidden reasoning")
             }

      assert stop_meta.response_payload.context == nil
      assert stop_meta.response_payload.message == nil
      refute inspect(start_meta.request_payload) =~ "private chain"
      refute inspect(start_meta.request_payload) =~ "hidden reasoning"
    end
  end

  describe "response payloads" do
    test "sanitizes ReqLLM structs nested in opaque response bodies" do
      nested_response = chat_response(%Message{role: :assistant, content: []})

      body = %{
        "response" => nested_response,
        "context" => Context.new([Context.user("hi")]),
        "message" => "not a message",
        "tool" => ReqLLM.Tool.new!(name: "t", description: "d", callback: fn _ -> {:ok, 1} end),
        "part" => ContentPart.text("p"),
        "uri" => URI.parse("https://example.com"),
        "reasoning" => %{
          "type" => "reasoning.summary",
          "summary" => [%{"text" => "abc"}, %ReqLLM.Message.ReasoningDetails{text: "de"}]
        },
        "thinking" => "redact me"
      }

      {_start, stop_meta} = run(:chat, [text: "hi"], %Req.Response{status: 200, body: body})
      payload = stop_meta.response_payload

      assert payload["response"].message.role == :assistant
      assert payload["response"].finish_reason == :stop
      assert [%{role: :user}] = payload["context"].messages

      assert payload["tool"] == %{
               name: "t",
               description: "d",
               strict: false,
               parameter_schema: %{}
             }

      assert payload["part"].text == "p"
      assert payload["uri"].host == "example.com"
      refute Map.has_key?(payload["uri"], :__struct__)

      assert payload["reasoning"] == %{
               "type" => "reasoning.summary",
               text: nil,
               redacted?: true,
               text_bytes: 5
             }

      assert payload["thinking"] == %{text: nil, redacted?: true, text_bytes: 9}
    end

    test "describes transcription results without the audio" do
      result = %ReqLLM.Transcription.Result{
        text: "hello world",
        segments: [%{text: "hello world", start_second: 0.0, end_second: 1.0}],
        language: "en",
        duration_in_seconds: 1.0
      }

      {_start, stop_meta} = run(:transcription, [audio_bytes: 10], result)

      assert stop_meta.response_payload == %{
               text: "hello world",
               segments: result.segments,
               language: "en",
               duration_in_seconds: 1.0
             }

      assert stop_meta.response_summary == %{
               text_bytes: 11,
               segment_count: 1,
               duration_in_seconds: 1.0
             }
    end

    test "summarizes a raw transcription body using the first duration field present" do
      body = %{"text" => "abc", "segments" => [%{}, %{}], "audio_duration" => 2.5}

      {_start, stop_meta} = run(:transcription, [audio_bytes: 10], body)

      expected = %{text_bytes: 3, segment_count: 2, duration_in_seconds: 2.5}
      assert stop_meta.response_payload == expected
      assert stop_meta.response_summary == expected
    end

    test "reports the byte size of raw speech audio" do
      {_start, stop_meta} = run(:speech, [text: "hi"], <<0, 1, 2, 3, 4>>)

      assert stop_meta.response_payload == %{audio_bytes: 5}
      assert stop_meta.response_summary == %{audio_bytes: 5}
    end

    test "counts embedding vectors in atom-keyed bodies" do
      body = %{data: [%{embedding: [0.1, 0.2]}, %{embedding: [0.3, 0.4]}]}

      {_start, stop_meta} = run(:embedding, [text: ["a", "b"]], body)

      assert stop_meta.response_payload == %{vector_count: 2, dimensions: 2}
      assert stop_meta.response_summary == %{vector_count: 2, dimensions: 2}
    end

    test "reports no top score for an empty rerank result" do
      {_start, empty} =
        run(:rerank, [query: "q", documents: []], %ReqLLM.RerankResponse{results: []})

      assert empty.response_summary == %{result_count: 0, top_score: nil}

      results = [%{index: 1, relevance_score: 0.9}, %{index: 0, relevance_score: 0.2}]

      {_start, ranked} =
        run(:rerank, [query: "q", documents: ["a", "b"]], %ReqLLM.RerankResponse{
          results: results
        })

      assert ranked.response_summary == %{result_count: 2, top_score: 0.9}
    end
  end
end

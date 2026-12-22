defmodule ReqLLM.Providers.Google.ResponseShapesDecodingTest do
  @moduledoc """
  Google decoding of embedding batches, image responses, sparse candidates and raw stream maps.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google
  alias ReqLLM.StreamChunk

  describe "embedding responses" do
    test "batch embeddings keep their order and accept nested embedding values" do
      body = %{
        "embeddings" => [
          %{"values" => [0.1, 0.2]},
          %{"embedding" => %{"values" => [0.3]}},
          %{"unexpected" => true}
        ],
        "usageMetadata" => %{"promptTokenCount" => 6}
      }

      assert decode(:embedding, body) == %{
               "data" => [
                 %{"index" => 0, "embedding" => [0.1, 0.2]},
                 %{"index" => 1, "embedding" => [0.3]},
                 %{"index" => 2, "embedding" => []}
               ],
               "usageMetadata" => %{"promptTokenCount" => 6}
             }
    end

    test "batch embeddings without usage metadata omit it" do
      assert decode(:embedding, %{"embeddings" => [%{"values" => [1.0]}]}) == %{
               "data" => [%{"index" => 0, "embedding" => [1.0]}]
             }
    end

    test "bodies that are not embeddings pass through unchanged" do
      assert decode(:embedding, %{"note" => "empty"}) == %{"note" => "empty"}
    end
  end

  describe "Gemini image responses" do
    test "decodes snake_case inline data and skips parts that carry no image" do
      png = Base.encode64(<<137, 80, 78, 71>>)

      body = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{"inline_data" => %{"data" => png, "mime_type" => "image/png"}},
                %{"inlineData" => %{"data" => png}},
                %{"functionCall" => %{"name" => "noop"}},
                %{"text" => ""}
              ]
            }
          },
          %{"finishReason" => "SAFETY"}
        ]
      }

      response = decode(:image, body, model: "gemini-2.5-flash-image")

      assert [%ContentPart{type: :image, media_type: "image/png", data: <<137, 80, 78, 71>>}] =
               response.message.content
    end

    test "a body without candidates yields an empty assistant message" do
      response = decode(:image, %{"promptFeedback" => %{"blockReason" => "OTHER"}})

      assert response.message.content == []

      assert response.provider_meta["google"] == %{
               "promptFeedback" => %{"blockReason" => "OTHER"}
             }
    end

    test "Imagen predictions stored in Cloud Storage decode as image URLs" do
      body = %{
        "predictions" => [
          %{"gcsUri" => "gs://bucket/out.png", "mimeType" => "image/png"},
          %{"raiFilteredReason" => "filtered"}
        ]
      }

      response = decode(:image, body, model: "imagen-4.0-generate-001")

      assert [%ContentPart{type: :image_url, url: "gs://bucket/out.png"} = part] =
               response.message.content

      assert part.metadata[:media_type] == "image/png"
    end
  end

  describe "sparse chat candidates" do
    test "a candidate with empty content keeps its normalized finish reason" do
      body = %{"candidates" => [%{"content" => %{}, "finishReason" => "RECITATION"}]}

      response = decode(:chat, body)

      assert response.finish_reason == :content_filter
      assert ReqLLM.Response.text(response) == ""
    end

    test "a candidate with neither content nor finish reason stops normally" do
      response = decode(:chat, %{"candidates" => [%{"index" => 0}]})

      assert response.finish_reason == :stop
      assert ReqLLM.Response.text(response) == ""
    end

    test "grounding sources keep untitled web chunks and drop non-web chunks" do
      body = %{
        "candidates" => [
          %{
            "content" => %{"parts" => [%{"text" => "Answer"}]},
            "finishReason" => "STOP",
            "groundingMetadata" => %{
              "groundingChunks" => [
                %{"web" => %{"uri" => "https://a.test"}},
                %{"retrievedContext" => %{"uri" => "gs://doc"}}
              ]
            }
          }
        ]
      }

      response = decode(:chat, body)

      assert response.provider_meta["google"]["sources"] == [%{"uri" => "https://a.test"}]
    end

    test "grounding metadata without chunks has no sources" do
      body = %{
        "candidates" => [
          %{
            "content" => %{"parts" => [%{"text" => "Answer"}]},
            "finishReason" => "STOP",
            "groundingMetadata" => %{"webSearchQueries" => ["q"]}
          }
        ]
      }

      assert decode(:chat, body).provider_meta["google"]["sources"] == []
    end
  end

  describe "raw stream maps" do
    setup do
      {:ok, model} = ReqLLM.model("google:gemini-2.5-flash")
      %{model: model}
    end

    test "decodes a JSON array element that is not wrapped in an SSE event", %{model: model} do
      data = %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "Hi"}]}}]}

      assert {[%StreamChunk{type: :content, text: "Hi"}], [%{"text" => "Hi"}]} =
               Google.decode_stream_event(data, model, [])
    end

    test "content with grounding metadata emits the sources as provider meta", %{model: model} do
      data = %{
        "candidates" => [
          %{
            "content" => %{"parts" => [%{"text" => "Hi"}]},
            "groundingMetadata" => %{
              "groundingChunks" => [%{"web" => %{"uri" => "https://a.test", "title" => "A"}}]
            }
          }
        ]
      }

      assert [%StreamChunk{type: :content, text: "Hi"}, %StreamChunk{type: :meta, metadata: meta}] =
               Google.decode_stream_event(%{data: data}, model)

      assert meta.provider_meta["google"]["sources"] == [
               %{"uri" => "https://a.test", "title" => "A"}
             ]
    end

    test "events without candidates or usage decode to nothing", %{model: model} do
      assert Google.decode_stream_event(%{data: %{"modelVersion" => "x"}}, model) == []
      assert Google.decode_stream_event(%{data: "keepalive"}, model) == []

      assert Google.decode_stream_event(%{event: "done"}, model, [%{"text" => "kept"}]) ==
               {[], [%{"text" => "kept"}]}

      assert Google.decode_stream_event(%{data: "[DONE]"}, model, [%{"text" => "kept"}]) ==
               {[], [%{"text" => "kept"}]}
    end

    test "unsigned function calls carry only their id", %{model: model} do
      data = %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{"functionCall" => %{"id" => "fc_1", "name" => "lookup", "args" => %{"q" => 1}}}
              ]
            }
          }
        ]
      }

      assert [
               %StreamChunk{
                 type: :tool_call,
                 name: "lookup",
                 arguments: %{"q" => 1},
                 metadata: meta
               }
             ] =
               Google.decode_stream_event(%{data: data}, model)

      assert meta == %{id: "fc_1"}
    end
  end

  defp decode(operation, body, opts \\ []) do
    model = Keyword.get(opts, :model, "gemini-2.5-flash")

    request = %Req.Request{
      options: [
        operation: operation,
        model: model,
        stream: false,
        context: %ReqLLM.Context{messages: []}
      ]
    }

    {_req, resp} = Google.decode_response({request, %Req.Response{status: 200, body: body}})
    resp.body
  end
end

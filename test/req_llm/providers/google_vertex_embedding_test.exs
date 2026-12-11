defmodule ReqLLM.Providers.GoogleVertex.EmbeddingTest do
  @moduledoc """
  Unit tests for Google Vertex AI embedding support.

  Gemini embedding models go through `embedContent` (one input) and
  `batchEmbedContents` (a list of inputs), which accept content parts; older
  text models such as `text-embedding-005` keep the `predict` endpoint.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.GoogleVertex

  @model_spec "google_vertex:gemini-embedding-001"
  @multimodal_spec "google_vertex:gemini-embedding-2"
  @predict_spec %{provider: :google_vertex, id: "text-embedding-005"}

  @base_opts [
    access_token: "test-token",
    project_id: "test-project",
    region: "us-central1"
  ]

  @env_vars [
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_CLOUD_PROJECT",
    "GOOGLE_CLOUD_REGION"
  ]

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)
  end

  defp prepare!(model_spec, input, opts \\ []) do
    {:ok, request} =
      GoogleVertex.prepare_request(:embedding, model_spec, input, Keyword.merge(@base_opts, opts))

    request
  end

  defp body(model_spec, input, opts \\ []) do
    prepare!(model_spec, input, opts).options[:json]
  end

  defp decode(body) do
    request = Request.new(private: %{operation: :embedding})
    response = HTTPResponse.new(status: 200, body: body)
    {:ok, decoded} = GoogleVertex.decode_embedding_response(request, response)
    decoded
  end

  describe "multimodal_embedding?/1" do
    test "is true for multimodal Gemini embedding models" do
      assert GoogleVertex.multimodal_embedding?(ReqLLM.model!(@multimodal_spec))
    end

    test "is false for text-only Gemini embedding models" do
      refute GoogleVertex.multimodal_embedding?(ReqLLM.model!(@model_spec))

      refute GoogleVertex.multimodal_embedding?(
               ReqLLM.model!(%{provider: :google_vertex, id: "gemini-embedding-exp-03-07"})
             )
    end

    test "is false for predict-only text models" do
      refute GoogleVertex.multimodal_embedding?(ReqLLM.model!(@predict_spec))
    end
  end

  describe "prepare_request(:embedding, ...) embedContent" do
    test "posts a single input to embedContent" do
      url = Request.build_url(prepare!(@multimodal_spec, "Hello world"))

      assert url =~
               "us-central1-aiplatform.googleapis.com/v1/projects/test-project/locations/us-central1/publishers/google/models/gemini-embedding-2:embedContent"
    end

    test "sends a string as one text part with no config" do
      assert body(@multimodal_spec, "Hello world") == %{
               "content" => %{"parts" => [%{"text" => "Hello world"}]}
             }
    end

    test "uses embedContent for gemini-embedding-001 too" do
      request = prepare!(@model_spec, "Hello", task_type: "RETRIEVAL_QUERY")

      assert Request.build_url(request) =~ "gemini-embedding-001:embedContent"

      assert request.options[:json] == %{
               "content" => %{"parts" => [%{"text" => "Hello"}]},
               "embedContentConfig" => %{"taskType" => "RETRIEVAL_QUERY"}
             }
    end

    test "puts options in embedContentConfig, keeping explicit false values" do
      config =
        body(@multimodal_spec, "Hello",
          dimensions: 768,
          task_type: "RETRIEVAL_QUERY",
          document_ocr: false,
          audio_track_extraction: true
        )["embedContentConfig"]

      assert config == %{
               "outputDimensionality" => 768,
               "taskType" => "RETRIEVAL_QUERY",
               "documentOcr" => false,
               "audioTrackExtraction" => true
             }
    end

    test "reads options from provider_options" do
      assert %{"embedContentConfig" => %{"outputDimensionality" => 128, "documentOcr" => true}} =
               body(@multimodal_spec, "Hello",
                 provider_options: [dimensions: 128, document_ocr: true]
               )
    end

    test "posts a list of inputs to batchEmbedContents with the config on each request" do
      request = prepare!(@multimodal_spec, ["Hello", "World"], dimensions: 256)

      assert Request.build_url(request) =~ "gemini-embedding-2:batchEmbedContents"

      assert request.options[:json] == %{
               "requests" => [
                 %{
                   "content" => %{"parts" => [%{"text" => "Hello"}]},
                   "embedContentConfig" => %{"outputDimensionality" => 256}
                 },
                 %{
                   "content" => %{"parts" => [%{"text" => "World"}]},
                   "embedContentConfig" => %{"outputDimensionality" => 256}
                 }
               ]
             }
    end

    test "uses the multi-region host for us and eu" do
      request = prepare!(@multimodal_spec, "Hello", region: "us")

      assert Request.build_url(request) =~
               "aiplatform.us.rep.googleapis.com/v1/projects/test-project/locations/us/publishers/google/models/gemini-embedding-2:embedContent"
    end
  end

  describe "prepare_request(:embedding, ...) content parts" do
    test "sends image data inline" do
      png = <<137, 80, 78, 71>>

      assert body(@multimodal_spec, ContentPart.image(png, "image/png")) == %{
               "content" => %{
                 "parts" => [
                   %{"inlineData" => %{"mimeType" => "image/png", "data" => Base.encode64(png)}}
                 ]
               }
             }
    end

    test "sends file data inline" do
      part = ContentPart.file("%PDF-1.7", "doc.pdf", "application/pdf")

      assert %{"content" => %{"parts" => [%{"inlineData" => inline}]}} =
               body(@multimodal_spec, part)

      assert inline == %{"mimeType" => "application/pdf", "data" => Base.encode64("%PDF-1.7")}
    end

    test "sends a Cloud Storage URL as fileData, inferring the media type from the path" do
      assert %{"content" => %{"parts" => [part]}} =
               body(@multimodal_spec, ContentPart.image_url("gs://bucket/photos/site.jpg"))

      assert part == %{
               "fileData" => %{
                 "fileUri" => "gs://bucket/photos/site.jpg",
                 "mimeType" => "image/jpeg"
               }
             }
    end

    test "prefers an explicit media type over the path" do
      part = %ContentPart{type: :video_url, url: "gs://bucket/clip.mov", media_type: "video/mp4"}

      assert %{"content" => %{"parts" => [%{"fileData" => file_data}]}} =
               body(@multimodal_spec, part)

      assert file_data == %{"fileUri" => "gs://bucket/clip.mov", "mimeType" => "video/mp4"}
    end

    test "rejects a URL whose media type cannot be inferred" do
      assert {:error, error} =
               GoogleVertex.prepare_request(
                 :embedding,
                 @multimodal_spec,
                 ContentPart.video_url("gs://bucket/clip"),
                 @base_opts
               )

      assert Exception.message(error) =~ "set the part's media_type"
    end

    test "rejects a file ID with no media type that cannot be inferred" do
      part = %ContentPart{type: :file, file_id: "gs://bucket/upload"}

      assert {:error, error} =
               GoogleVertex.prepare_request(:embedding, @multimodal_spec, part, @base_opts)

      assert Exception.message(error) =~ "set the part's media_type"
    end

    test "sends a file ID as fileData with its media type" do
      part = ContentPart.file_id("gs://bucket/audio/call.mp3", "audio/mpeg")

      assert %{"content" => %{"parts" => [%{"fileData" => file_data}]}} =
               body(@multimodal_spec, part)

      assert file_data == %{"fileUri" => "gs://bucket/audio/call.mp3", "mimeType" => "audio/mpeg"}
    end

    test "decodes a base64 data URL into inline data" do
      data = Base.encode64("jpeg-bytes")
      part = ContentPart.image_url("data:image/jpeg;base64," <> data)

      assert %{"content" => %{"parts" => [%{"inlineData" => inline}]}} =
               body(@multimodal_spec, part)

      assert inline == %{"mimeType" => "image/jpeg", "data" => data}
    end

    test "embeds an input made of several parts as one content" do
      input = ["Colosseum", ContentPart.text("at dusk"), ContentPart.image_url("gs://b/c.png")]

      assert body(@multimodal_spec, [input]) == %{
               "requests" => [
                 %{
                   "content" => %{
                     "parts" => [
                       %{"text" => "Colosseum"},
                       %{"text" => "at dusk"},
                       %{"fileData" => %{"fileUri" => "gs://b/c.png", "mimeType" => "image/png"}}
                     ]
                   }
                 }
               ]
             }
    end

    test "mixes strings, parts and multi-part inputs in one batch" do
      inputs = [
        "plain text",
        ContentPart.image_url("gs://b/one.webp"),
        ["caption", ContentPart.image_url("gs://b/two.png")]
      ]

      assert %{"requests" => [first, second, third]} = body(@multimodal_spec, inputs)
      assert first["content"]["parts"] == [%{"text" => "plain text"}]
      assert [%{"fileData" => %{"mimeType" => "image/webp"}}] = second["content"]["parts"]
      assert [%{"text" => "caption"}, %{"fileData" => _}] = third["content"]["parts"]
    end

    test "rejects data without a media type" do
      part = %ContentPart{type: :image, data: "bytes", media_type: nil}

      assert {:error, error} =
               GoogleVertex.prepare_request(:embedding, @multimodal_spec, part, @base_opts)

      assert Exception.message(error) =~ "has no media type"
    end

    test "rejects a part with nothing to send" do
      assert {:error, error} =
               GoogleVertex.prepare_request(
                 :embedding,
                 @multimodal_spec,
                 %ContentPart{type: :image_url},
                 @base_opts
               )

      assert Exception.message(error) =~ "no text, data, URL or file ID"
    end

    test "rejects content parts and multi-part inputs for text-only Gemini embedding models" do
      for input <- [
            ContentPart.image("png", "image/png"),
            ContentPart.image_url("gs://b/c.png"),
            ContentPart.text("Colosseum"),
            ["caption", ContentPart.file("%PDF", "doc.pdf", "application/pdf")],
            [["Colosseum", "at dusk"]]
          ] do
        assert {:error, error} =
                 GoogleVertex.prepare_request(:embedding, @model_spec, input, @base_opts)

        assert Exception.message(error) =~ "embeds plain strings only"
      end
    end

    test "rejects a file owned by another provider" do
      part = ContentPart.owned_file_id("gs://b/doc.pdf", :openai)

      assert {:error, %ReqLLM.Error.Invalid.ProviderFileReference{reason: :provider_mismatch}} =
               GoogleVertex.prepare_request(:embedding, @multimodal_spec, part, @base_opts)
    end

    test "rejects an expired Vertex file reference" do
      part =
        ContentPart.owned_file_id("gs://b/doc.pdf", :google_vertex,
          expires_at: ~U[2020-01-01 00:00:00Z]
        )

      assert {:error, %ReqLLM.Error.Invalid.ProviderFileReference{reason: :expired}} =
               GoogleVertex.prepare_request(:embedding, @multimodal_spec, part, @base_opts)
    end

    test "sends an active Vertex file reference as fileData" do
      part =
        ContentPart.owned_file_id("gs://b/doc.pdf", :google_vertex,
          expires_at: DateTime.add(DateTime.utc_now(), 3600)
        )

      assert %{"content" => %{"parts" => [%{"fileData" => file_data}]}} =
               body(@multimodal_spec, part)

      assert file_data == %{"fileUri" => "gs://b/doc.pdf", "mimeType" => "application/pdf"}
    end

    test "rejects a data URL that is not base64" do
      part = ContentPart.image_url("data:text/plain,hello")

      assert {:error, error} =
               GoogleVertex.prepare_request(:embedding, @multimodal_spec, part, @base_opts)

      assert Exception.message(error) =~ "not base64-encoded"
    end
  end

  describe "prepare_request(:embedding, ...) predict" do
    test "builds the predict endpoint URL for text models" do
      url = Request.build_url(prepare!(@predict_spec, "Hello world"))

      assert url =~
               "us-central1-aiplatform.googleapis.com/v1/projects/test-project/locations/us-central1/publishers/google/models/text-embedding-005:predict"
    end

    test "formats single text as instances array" do
      assert %{"instances" => [%{"content" => "Hello world"}]} =
               body(@predict_spec, "Hello world")
    end

    test "includes outputDimensionality in parameters when dimensions specified" do
      assert %{"parameters" => %{"outputDimensionality" => 768}} =
               body(@predict_spec, "Hello", dimensions: 768)
    end

    test "includes task_type in instance when specified" do
      assert %{"instances" => [%{"content" => "Hello", "task_type" => "RETRIEVAL_QUERY"}]} =
               body(@predict_spec, "Hello", task_type: "RETRIEVAL_QUERY")
    end

    test "formats multiple texts as instances array" do
      assert %{
               "instances" => [
                 %{"content" => "Hello"},
                 %{"content" => "World"},
                 %{"content" => "Test"}
               ]
             } = body(@predict_spec, ["Hello", "World", "Test"])
    end

    test "applies task_type to all instances in batch" do
      %{"instances" => instances} =
        body(@predict_spec, ["A", "B"], task_type: "RETRIEVAL_DOCUMENT")

      assert Enum.all?(instances, &(&1["task_type"] == "RETRIEVAL_DOCUMENT"))
    end

    test "rejects content parts" do
      assert {:error, error} =
               GoogleVertex.prepare_request(
                 :embedding,
                 @predict_spec,
                 ContentPart.image_url("gs://b/c.png"),
                 @base_opts
               )

      assert Exception.message(error) =~ "embeds plain strings only"
    end
  end

  describe "prepare_request(:embedding, ...) with global region" do
    test "uses global base URL" do
      request = prepare!(@model_spec, "Hello", region: "global")

      assert Request.build_url(request) =~
               "aiplatform.googleapis.com/v1/projects/test-project/locations/global"
    end
  end

  describe "prepare_request(:embedding, ...) credentials" do
    test "raises without project_id" do
      assert_raise ArgumentError, ~r/project ID required/, fn ->
        GoogleVertex.prepare_request(:embedding, @model_spec, "Hello", access_token: "tok")
      end
    end

    test "accepts credentials inside provider_options" do
      opts = [
        provider_options: [
          access_token: "test-token",
          project_id: "test-project",
          region: "us-central1"
        ]
      ]

      {:ok, request} =
        GoogleVertex.prepare_request(:embedding, @model_spec, "Hello world", opts)

      url = Request.build_url(request)
      assert url =~ "us-central1-aiplatform.googleapis.com"
      assert url =~ "projects/test-project"
    end

    test "top-level credentials take precedence over provider_options" do
      opts = [
        access_token: "top-level-token",
        project_id: "top-project",
        region: "eu-west1",
        provider_options: [
          access_token: "nested-token",
          project_id: "nested-project",
          region: "us-central1"
        ]
      ]

      {:ok, request} =
        GoogleVertex.prepare_request(:embedding, @model_spec, "Hello", opts)

      url = Request.build_url(request)
      assert url =~ "eu-west1-aiplatform.googleapis.com"
      assert url =~ "projects/top-project"
    end
  end

  describe "decode_embedding_response/2" do
    test "normalizes an embedContent response" do
      body = %{
        "embedding" => %{"values" => [0.1, -0.2, 0.3]},
        "usageMetadata" => %{"promptTokenCount" => 4, "totalTokenCount" => 4},
        "truncated" => false
      }

      assert decode(body) == %{"data" => [%{"index" => 0, "embedding" => [0.1, -0.2, 0.3]}]}
    end

    test "normalizes a batchEmbedContents response preserving order" do
      body = %{
        "embeddings" => [%{"values" => [0.1, 0.2]}, %{"values" => [0.3, 0.4]}],
        "usageMetadata" => %{"promptTokenCount" => 6}
      }

      assert decode(body) == %{
               "data" => [
                 %{"index" => 0, "embedding" => [0.1, 0.2]},
                 %{"index" => 1, "embedding" => [0.3, 0.4]}
               ]
             }
    end

    test "normalizes single prediction to OpenAI format" do
      body = %{
        "predictions" => [
          %{
            "embeddings" => %{
              "values" => [0.1, -0.2, 0.3],
              "statistics" => %{"token_count" => 2}
            }
          }
        ]
      }

      assert %{"data" => [%{"index" => 0, "embedding" => [0.1, -0.2, 0.3]}]} = decode(body)
    end

    test "normalizes multiple predictions preserving order" do
      body = %{
        "predictions" => [
          %{"embeddings" => %{"values" => [0.1, 0.2]}},
          %{"embeddings" => %{"values" => [0.3, 0.4]}},
          %{"embeddings" => %{"values" => [0.5, 0.6]}}
        ]
      }

      assert %{"data" => data} = decode(body)
      assert Enum.map(data, & &1["index"]) == [0, 1, 2]
      assert Enum.map(data, & &1["embedding"]) == [[0.1, 0.2], [0.3, 0.4], [0.5, 0.6]]
    end

    test "rejects a batch entry with no vector" do
      for body <- [
            %{"embeddings" => [%{"values" => [0.1]}, %{}]},
            %{"embeddings" => [%{"values" => "0.1"}]},
            %{"embedding" => %{}},
            %{"predictions" => [%{"embeddings" => %{"values" => [0.1]}}, %{"embeddings" => %{}}]}
          ] do
        request = Request.new(private: %{operation: :embedding})
        response = HTTPResponse.new(status: 200, body: body)

        assert {:error, %ReqLLM.Error.API.Response{status: 200} = error} =
                 GoogleVertex.decode_embedding_response(request, response)

        assert Exception.message(error) =~ "has no vector at index"
      end
    end

    test "returns structured API error for non-200 responses" do
      request = Request.new(private: %{operation: :embedding})
      response = HTTPResponse.new(status: 400, body: %{"error" => "bad request"})

      assert {:error, %ReqLLM.Error.API.Response{status: 400} = error} =
               GoogleVertex.decode_embedding_response(request, response)

      assert error.response_body == %{"error" => "bad request"}
    end
  end

  describe "extract_usage/2 for embeddings" do
    test "extracts token counts from prediction statistics" do
      {:ok, model} = ReqLLM.model(@predict_spec)

      body = %{
        "predictions" => [
          %{"embeddings" => %{"statistics" => %{"token_count" => 2}}},
          %{"embeddings" => %{"statistics" => %{"token_count" => 3}}}
        ]
      }

      assert {:ok, usage} = GoogleVertex.extract_usage(body, model)
      assert usage.input_tokens == 5
      assert usage.output_tokens == 0
      assert usage.total_tokens == 5
    end

    test "extracts token counts from embedContent usage metadata" do
      {:ok, model} = ReqLLM.model(@multimodal_spec)

      body = %{
        "embedding" => %{"values" => [0.1]},
        "usageMetadata" => %{"promptTokenCount" => 262, "totalTokenCount" => 262}
      }

      assert {:ok, %{input_tokens: 262, output_tokens: 0, total_tokens: 262}} =
               GoogleVertex.extract_usage(body, model)
    end

    test "extracts token counts from batchEmbedContents usage metadata" do
      {:ok, model} = ReqLLM.model(@multimodal_spec)

      body = %{
        "embeddings" => [%{"values" => [0.1]}, %{"values" => [0.2]}],
        "usageMetadata" => %{"promptTokenCount" => 9}
      }

      assert {:ok, %{input_tokens: 9, output_tokens: 0, total_tokens: 9}} =
               GoogleVertex.extract_usage(body, model)
    end

    test "leaves Gemini chat usage to the Gemini formatter" do
      {:ok, model} = ReqLLM.model("google_vertex:gemini-2.5-flash")

      body = %{
        "candidates" => [%{"content" => %{"parts" => [%{"text" => "hi"}]}}],
        "usageMetadata" => %{
          "promptTokenCount" => 5,
          "candidatesTokenCount" => 7,
          "totalTokenCount" => 12
        }
      }

      assert {:ok, %{input_tokens: 5, output_tokens: 7}} =
               GoogleVertex.extract_usage(body, model)
    end
  end
end

defmodule ReqLLM.EmbeddingTest do
  @moduledoc """
  Test suite for embedding functionality across all providers.

  This test suite covers:
  - Single text embedding generation
  - Batch text embedding generation
  - Model validation for embedding support
  - Provider-specific functionality
  - Error handling
  """

  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.Embedding

  defmodule SlowHTTP do
  end

  defmodule SingleDimensionMismatchHTTP do
  end

  defmodule BatchDimensionMismatchHTTP do
  end

  defp vllm_embedding_model do
    LLMDB.Model.new!(%{
      provider: :vllm,
      id: "embedding-model",
      capabilities: %{embeddings: true}
    })
  end

  defp setup_telemetry do
    test_pid = self()
    ref = System.unique_integer([:positive])
    handler_id = "embedding-usage-handler-#{ref}"

    :telemetry.attach(
      handler_id,
      [:req_llm, :token_usage],
      fn name, measurements, metadata, _ ->
        send(test_pid, {:telemetry_event, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "supported_models/0" do
    test "returns list of available embedding models" do
      models = Embedding.supported_models()

      assert is_list(models)
      refute Enum.empty?(models)

      # Should include OpenAI models
      assert "openai:text-embedding-3-small" in models
      assert "openai:text-embedding-3-large" in models
      assert "openai:text-embedding-ada-002" in models

      # Should include Google model if available
      if "google:gemini-embedding-001" in models do
        assert "google:gemini-embedding-001" in models
      end
    end

    test "all returned models follow provider:model format" do
      models = Embedding.supported_models()

      for model <- models do
        assert [provider, model_id] = String.split(model, ":", parts: 2)
        assert provider =~ ~r/^[a-z_]+$/i
        assert model_id != ""
      end
    end
  end

  describe "validate_model/1" do
    test "validates OpenAI embedding models" do
      assert {:ok, model} = Embedding.validate_model("openai:text-embedding-3-small")
      assert model.provider == :openai
      assert model.model == "text-embedding-3-small"
    end

    test "validates Google embedding model if available" do
      case Embedding.validate_model("google:gemini-embedding-001") do
        {:ok, model} ->
          assert model.provider == :google
          assert model.model == "gemini-embedding-001"

        {:error, _} ->
          # May not be implemented yet
          :ok
      end
    end

    test "rejects non-embedding models" do
      assert {:error, error} = Embedding.validate_model("openai:gpt-4o")
      assert Exception.message(error) =~ "does not support embedding operations"
    end

    test "rejects unsupported providers" do
      assert {:error, :unknown_provider} = Embedding.validate_model("unsupported:model")
    end

    test "handles various model input formats" do
      # String format
      assert {:ok, _} = Embedding.validate_model("openai:text-embedding-3-small")

      # Model struct format
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")
      assert {:ok, _} = Embedding.validate_model(model)

      # Tuple format (if supported)
      assert {:ok, _} = Embedding.validate_model({:openai, id: "text-embedding-3-small"})
    end

    test "accepts inline embedding models outside the catalog" do
      assert {:ok, %LLMDB.Model{id: "text-embedding-4"}} =
               Embedding.validate_model(%{provider: :openai, id: "text-embedding-4"})
    end

    test "accepts inline embedding models declared via capabilities" do
      assert {:ok, %LLMDB.Model{id: "custom-embed"}} =
               Embedding.validate_model(%{
                 provider: :openai,
                 id: "custom-embed",
                 capabilities: %{embeddings: true}
               })
    end

    test "accepts mistral embedding models via provider fallback" do
      assert {:ok, %LLMDB.Model{provider: :mistral, id: "mistral-embed"}} =
               Embedding.validate_model("mistral:mistral-embed")
    end
  end

  describe "embed/3 - basic functionality" do
    test "rejects non-embedding models" do
      assert {:error, error} = Embedding.embed("openai:gpt-4o", "Hello")
      assert Exception.message(error) =~ "does not support embedding operations"
    end

    test "rejects unsupported providers" do
      assert {:error, :unknown_provider} = Embedding.embed("unsupported:model", "Hello")
    end

    test "enforces the total timeout for non-generation model calls" do
      Req.Test.stub(SlowHTTP, fn conn ->
        Process.sleep(200)

        Req.Test.json(conn, %{
          "data" => [%{"embedding" => [0.1, 0.2], "index" => 0}],
          "usage" => %{"prompt_tokens" => 1, "total_tokens" => 1}
        })
      end)

      assert {:error, %ReqLLM.Error.API.Timeout{kind: :total, timeout: 20}} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 "Hello",
                 api_key: "test-key",
                 total_timeout: 20,
                 req_http_options: [plug: {Req.Test, SlowHTTP}]
               )
    end

    test "rejects a single embedding with unexpected dimensions" do
      Req.Test.stub(SingleDimensionMismatchHTTP, fn conn ->
        assert conn.body_params["dimensions"] == 2

        Req.Test.json(conn, %{
          "data" => [%{"embedding" => [0.1, 0.2, 0.3], "index" => 0}]
        })
      end)

      assert {:error,
              %ReqLLM.Error.API.Response{
                reason: "Embedding dimension mismatch: expected 2, got 3",
                response_body: %{actual_dimensions: 3, expected_dimensions: 2}
              }} =
               Embedding.embed(vllm_embedding_model(), "Hello",
                 dimensions: 2,
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, SingleDimensionMismatchHTTP}]
               )
    end

    test "rejects a batch embedding with inconsistent dimensions" do
      Req.Test.stub(BatchDimensionMismatchHTTP, fn conn ->
        assert conn.body_params["dimensions"] == 2

        Req.Test.json(conn, %{
          "data" => [
            %{"embedding" => [0.1, 0.2], "index" => 0},
            %{"embedding" => [0.3, 0.4, 0.5], "index" => 1}
          ]
        })
      end)

      assert {:error,
              %ReqLLM.Error.API.Response{
                reason: "Embedding dimension mismatch: expected 2, got 3",
                response_body: %{actual_dimensions: 3, expected_dimensions: 2}
              }} =
               Embedding.embed(vllm_embedding_model(), ["Hello", "World"],
                 dimensions: 2,
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, BatchDimensionMismatchHTTP}]
               )
    end
  end

  describe "embed/3 - Google Vertex usage metadata" do
    setup do
      Req.Test.stub(__MODULE__, fn conn ->
        assert String.ends_with?(conn.request_path, "gemini-embedding-001:embedContent")

        Req.Test.json(conn, %{
          "embedding" => %{"values" => [0.1, -0.2, 0.3]},
          "usageMetadata" => %{"promptTokenCount" => 2, "totalTokenCount" => 2}
        })
      end)

      setup_telemetry()
    end

    test "emits telemetry and returns usage for embeddings" do
      {:ok, %{embedding: embedding, usage: usage}} =
        Embedding.embed(
          "google_vertex:gemini-embedding-001",
          "Hello world",
          access_token: "test-token",
          project_id: "test-project",
          region: "us-central1",
          return_usage: true,
          req_http_options: [plug: {Req.Test, __MODULE__}]
        )

      assert embedding == [0.1, -0.2, 0.3]
      assert usage.input == 2

      assert_receive {:telemetry_event, [:req_llm, :token_usage], measurements,
                      %{model: %LLMDB.Model{provider: :google_vertex, id: "gemini-embedding-001"}} =
                        metadata}

      assert measurements.tokens.input == 2
      assert metadata.model.provider == :google_vertex
      assert metadata.model.id == "gemini-embedding-001"
    end
  end

  describe "embed/3 - multimodal inputs" do
    @vertex_opts [access_token: "test-token", project_id: "test-project", region: "us"]

    test "embeds a content part through Google Vertex embedContent" do
      Req.Test.stub(__MODULE__.VertexSinglePart, fn conn ->
        assert String.ends_with?(conn.request_path, "gemini-embedding-2:embedContent")

        assert conn.body_params == %{
                 "content" => %{
                   "parts" => [
                     %{"fileData" => %{"fileUri" => "gs://b/c.png", "mimeType" => "image/png"}}
                   ]
                 }
               }

        Req.Test.json(conn, %{
          "embedding" => %{"values" => [0.6, 0.1, 0.8]},
          "usageMetadata" => %{"promptTokenCount" => 258, "totalTokenCount" => 258}
        })
      end)

      assert {:ok, %{embedding: [0.6, 0.1, 0.8], usage: usage}} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ReqLLM.Message.ContentPart.image_url("gs://b/c.png"),
                 @vertex_opts ++
                   [
                     return_usage: true,
                     req_http_options: [plug: {Req.Test, __MODULE__.VertexSinglePart}]
                   ]
               )

      assert usage.input == 258
    end

    test "embeds a multi-part input through Google Vertex batchEmbedContents" do
      Req.Test.stub(__MODULE__.VertexMultiPart, fn conn ->
        assert String.ends_with?(conn.request_path, "gemini-embedding-2:batchEmbedContents")

        assert conn.body_params == %{
                 "requests" => [
                   %{
                     "content" => %{
                       "parts" => [
                         %{"text" => "Colosseum"},
                         %{
                           "inlineData" => %{
                             "mimeType" => "image/png",
                             "data" => Base.encode64("png")
                           }
                         }
                       ]
                     },
                     "embedContentConfig" => %{"outputDimensionality" => 3}
                   }
                 ]
               }

        Req.Test.json(conn, %{
          "embeddings" => [%{"values" => [0.6, 0.1, 0.8]}],
          "usageMetadata" => %{"promptTokenCount" => 260, "totalTokenCount" => 260}
        })
      end)

      assert {:ok, [[0.6, 0.1, 0.8]]} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 [["Colosseum", ReqLLM.Message.ContentPart.image("png", "image/png")]],
                 @vertex_opts ++
                   [
                     dimensions: 3,
                     req_http_options: [plug: {Req.Test, __MODULE__.VertexMultiPart}]
                   ]
               )
    end

    test "summarizes content parts in request telemetry without their bytes" do
      test_pid = self()
      handler_id = "embedding-request-start-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:req_llm, :request, :start],
        fn _name, _measurements, metadata, _ -> send(test_pid, {:request_start, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__.VertexTelemetry, fn conn ->
        Req.Test.json(conn, %{"embeddings" => [%{"values" => [1.0]}, %{"values" => [1.0]}]})
      end)

      png = :binary.copy(<<0>>, 100)

      assert {:ok, [[1.0], [1.0]]} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ["Hello", ["cap", ReqLLM.Message.ContentPart.image(png, "image/png")]],
                 @vertex_opts ++
                   [
                     telemetry: [payloads: :raw],
                     req_http_options: [plug: {Req.Test, __MODULE__.VertexTelemetry}]
                   ]
               )

      assert_receive {:request_start,
                      %{model: %{provider: :google_vertex, id: "gemini-embedding-2"}} = metadata}

      assert metadata.request_summary == %{input_count: 2, input_bytes: 108}

      assert %{input: ["Hello", ["cap", %{type: :image, media_type: "image/png", bytes: 100}]]} =
               metadata.request_payload
    end

    test "reports a data URL in request telemetry by media type and size only" do
      test_pid = self()
      handler_id = "embedding-data-url-start-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:req_llm, :request, :start],
        fn _name, _measurements, metadata, _ -> send(test_pid, {:request_start, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__.VertexDataUrlTelemetry, fn conn ->
        Req.Test.json(conn, %{"embedding" => %{"values" => [1.0]}})
      end)

      encoded = Base.encode64(:binary.copy(<<255>>, 100))

      assert {:ok, [1.0]} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ReqLLM.Message.ContentPart.image_url("data:image/jpeg;base64," <> encoded),
                 @vertex_opts ++
                   [
                     telemetry: [payloads: :raw],
                     req_http_options: [plug: {Req.Test, __MODULE__.VertexDataUrlTelemetry}]
                   ]
               )

      assert_receive {:request_start,
                      %{model: %{provider: :google_vertex, id: "gemini-embedding-2"}} = metadata}

      assert %{input: [%{type: :image_url, media_type: "image/jpeg", bytes: 100} = part]} =
               metadata.request_payload

      refute Map.has_key?(part, :url)
      refute inspect(metadata, limit: :infinity, printable_limit: :infinity) =~ encoded
    end

    test "rejects media for a text-only Gemini embedding model before sending it" do
      Req.Test.stub(__MODULE__.VertexTextOnly, fn _conn -> flunk("request was sent") end)

      assert {:error, error} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-001",
                 ReqLLM.Message.ContentPart.image("png", "image/png"),
                 @vertex_opts ++
                   [req_http_options: [plug: {Req.Test, __MODULE__.VertexTextOnly}]]
               )

      assert Exception.message(error) =~
               "google_vertex:gemini-embedding-001 does not support ContentPart embedding inputs"
    end

    test "rejects content parts for providers without multimodal embeddings" do
      assert {:error, error} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 ReqLLM.Message.ContentPart.image_url("https://example.com/cat.png"),
                 api_key: "test-key"
               )

      assert Exception.message(error) =~
               "openai:text-embedding-3-small does not support ContentPart embedding inputs"
    end

    test "rejects multi-part string inputs for providers without multimodal embeddings" do
      for model <- ["openai:text-embedding-3-small", "google:gemini-embedding-001"] do
        assert {:error, error} =
                 Embedding.embed(model, [["title", "body"]], api_key: "test-key")

        assert Exception.message(error) =~ "inputs made of several parts"
      end
    end

    test "sends OpenAI batches of token IDs as before" do
      Req.Test.stub(__MODULE__.OpenAITokenIds, fn conn ->
        assert conn.body_params["input"] == [[15_496, 995], [31_373, 995]]

        Req.Test.json(conn, %{
          "data" => [
            %{"embedding" => [0.1], "index" => 0, "object" => "embedding"},
            %{"embedding" => [0.2], "index" => 1, "object" => "embedding"}
          ],
          "usage" => %{"prompt_tokens" => 4, "total_tokens" => 4}
        })
      end)

      assert {:ok, [[0.1], [0.2]]} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 [[15_496, 995], [31_373, 995]],
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__.OpenAITokenIds}]
               )
    end

    test "reports a mixed-case data URL in request telemetry by media type and size only" do
      test_pid = self()
      handler_id = "embedding-mixed-case-data-url-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:req_llm, :request, :start],
        fn _name, _measurements, metadata, _ -> send(test_pid, {:request_start, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Req.Test.stub(__MODULE__.VertexMixedCaseDataUrl, fn conn ->
        assert %{"content" => %{"parts" => [%{"inlineData" => %{"mimeType" => "image/jpeg"}}]}} =
                 conn.body_params

        Req.Test.json(conn, %{"embedding" => %{"values" => [1.0]}})
      end)

      encoded = Base.encode64(:binary.copy(<<255>>, 30))

      assert {:ok, [1.0]} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ReqLLM.Message.ContentPart.image_url("DaTa:image/jpeg;BASE64," <> encoded),
                 @vertex_opts ++
                   [
                     telemetry: [payloads: :raw],
                     req_http_options: [plug: {Req.Test, __MODULE__.VertexMixedCaseDataUrl}]
                   ]
               )

      assert_receive {:request_start, metadata}

      assert %{input: [%{type: :image_url, media_type: "image/jpeg", bytes: 30}]} =
               metadata.request_payload

      refute inspect(metadata, limit: :infinity, printable_limit: :infinity) =~ encoded
    end

    test "returns a response error when Google Vertex omits a vector" do
      Req.Test.stub(__MODULE__.VertexMissingVector, fn conn ->
        Req.Test.json(conn, %{"embeddings" => [%{"values" => [1.0]}, %{}]})
      end)

      assert {:error, %ReqLLM.Error.API.Request{cause: %ReqLLM.Error.API.Response{} = cause}} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ["one", "two"],
                 @vertex_opts ++
                   [req_http_options: [plug: {Req.Test, __MODULE__.VertexMissingVector}]]
               )

      assert cause.reason == "Google Vertex embedding response has no vector at index 1"
    end

    test "returns a response error when Google Vertex returns the wrong number of vectors" do
      for count <- [0, 1, 3] do
        Req.Test.stub(__MODULE__.VertexWrongVectorCount, fn conn ->
          assert length(conn.body_params["requests"]) == 2
          Req.Test.json(conn, %{"embeddings" => List.duplicate(%{"values" => [1.0]}, count)})
        end)

        assert {:error, %ReqLLM.Error.API.Request{cause: %ReqLLM.Error.API.Response{} = cause}} =
                 Embedding.embed(
                   "google_vertex:gemini-embedding-2",
                   ["one", "two"],
                   @vertex_opts ++
                     [req_http_options: [plug: {Req.Test, __MODULE__.VertexWrongVectorCount}]]
                 )

        assert cause.reason == "Google Vertex embedding count mismatch: expected 2, got #{count}"
      end
    end

    test "rejects content parts nested in a batch for providers without multimodal embeddings" do
      assert {:error, error} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 ["Hello", ["caption", ReqLLM.Message.ContentPart.text("more")]],
                 api_key: "test-key"
               )

      assert Exception.message(error) =~ "does not support ContentPart embedding inputs"
    end

    test "rejects content part types that cannot be embedded" do
      assert {:error, error} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ReqLLM.Message.ContentPart.thinking("hmm"),
                 @vertex_opts
               )

      assert Exception.message(error) =~ "a :thinking content part cannot be embedded"
    end

    test "rejects an empty multi-part input" do
      assert {:error, error} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 [ReqLLM.Message.ContentPart.text("Hello"), []],
                 @vertex_opts
               )

      assert Exception.message(error) =~ "needs at least one part"
    end

    test "rejects an empty input in a batch of strings" do
      Req.Test.stub(__MODULE__.VertexEmptyItem, fn _conn -> flunk("request was sent") end)

      assert {:error, error} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 ["valid", []],
                 @vertex_opts ++
                   [req_http_options: [plug: {Req.Test, __MODULE__.VertexEmptyItem}]]
               )

      assert Exception.message(error) =~ "needs at least one part"
    end

    test "rejects nested lists inside a multi-part input" do
      assert {:error, error} =
               Embedding.embed(
                 "google_vertex:gemini-embedding-2",
                 [[ReqLLM.Message.ContentPart.text("Hello"), ["nested"]]],
                 @vertex_opts
               )

      assert Exception.message(error) =~ "expected a string or a ContentPart"
    end
  end

  describe "embed/3 - Google usage metadata" do
    setup do
      Req.Test.stub(__MODULE__.GoogleEmbedUsage, fn conn ->
        Req.Test.json(conn, %{
          "embedding" => %{
            "values" => [0.1, -0.2, 0.3]
          },
          "usageMetadata" => %{
            "promptTokenCount" => 2,
            "totalTokenCount" => 2
          }
        })
      end)

      setup_telemetry()
    end

    test "emits telemetry and returns usage for embeddings" do
      {:ok, %{embedding: embedding, usage: usage}} =
        Embedding.embed(
          "google:gemini-embedding-001",
          "Hello world",
          api_key: "test-key",
          return_usage: true,
          req_http_options: [plug: {Req.Test, __MODULE__.GoogleEmbedUsage}]
        )

      assert embedding == [0.1, -0.2, 0.3]
      assert usage.input == 2
      assert usage.total_tokens == 2

      assert_receive {:telemetry_event, [:req_llm, :token_usage], measurements,
                      %{model: %LLMDB.Model{provider: :google, id: "gemini-embedding-001"}} =
                        metadata}

      assert measurements.tokens.input == 2
      assert measurements.tokens.total_tokens == 2
      assert metadata.model.provider == :google
      assert metadata.model.id == "gemini-embedding-001"
    end
  end

  describe "embed/3 - OpenAI cost metadata" do
    setup do
      Req.Test.stub(__MODULE__.OpenAIEmbedUsage, fn conn ->
        Req.Test.json(conn, %{
          "data" => [
            %{
              "embedding" => [0.1, -0.2, 0.3],
              "index" => 0,
              "object" => "embedding"
            }
          ],
          "model" => "text-embedding-3-small",
          "object" => "list",
          "usage" => %{
            "prompt_tokens" => 50_000,
            "total_tokens" => 50_000
          }
        })
      end)

      :ok
    end

    test "returns canonical usage with cost fields" do
      {:ok, %{embedding: embedding, usage: usage}} =
        Embedding.embed(
          "openai:text-embedding-3-small",
          "Hello world",
          api_key: "test-key",
          return_usage: true,
          req_http_options: [plug: {Req.Test, __MODULE__.OpenAIEmbedUsage}]
        )

      assert embedding == [0.1, -0.2, 0.3]
      assert usage.input == 50_000
      assert usage.input_tokens == 50_000
      assert usage.output == 0
      assert usage.output_tokens == 0
      assert usage.total_tokens == 50_000
      assert is_number(usage.input_cost)
      assert is_number(usage.output_cost)
      assert is_number(usage.reasoning_cost)
      assert is_number(usage.total_cost)
      assert usage.input_cost > 0
      assert usage.total_cost > 0
    end
  end

  describe "embed/3 - OpenRouter embeddings" do
    setup do
      Req.Test.stub(__MODULE__.OpenRouterEmbedUsage, fn conn ->
        body = conn.body_params

        assert conn.method == "POST"
        assert conn.request_path == "/api/v1/embeddings"
        assert body["model"] == "openai/text-embedding-3-small"
        assert body["input"] == "Hello world"
        assert body["dimensions"] == 16
        assert body["encoding_format"] == "float"
        assert body["input_type"] == "search_query"
        assert body["provider"] == %{"order" => ["openai"]}
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-key"]

        Req.Test.json(conn, %{
          "data" => [
            %{
              "embedding" => List.duplicate(0.1, 16),
              "index" => 0,
              "object" => "embedding"
            }
          ],
          "model" => "text-embedding-3-small",
          "object" => "list",
          "usage" => %{
            "prompt_tokens" => 1,
            "total_tokens" => 1
          }
        })
      end)

      :ok
    end

    test "embeds unverified OpenRouter embedding models with inline specs" do
      model =
        LLMDB.Model.new!(%{
          provider: :openrouter,
          id: "openai/text-embedding-3-small",
          capabilities: %{embeddings: true}
        })

      {:ok, %{embedding: embedding, usage: usage}} =
        Embedding.embed(
          model,
          "Hello world",
          api_key: "test-key",
          dimensions: 16,
          provider_options: [
            input_type: "search_query",
            openrouter_provider: %{order: ["openai"]}
          ],
          return_usage: true,
          req_http_options: [plug: {Req.Test, __MODULE__.OpenRouterEmbedUsage}]
        )

      assert length(embedding) == 16
      assert usage.input == 1
      assert usage.total_tokens == 1
    end
  end

  describe "embed_many/3 - basic functionality" do
    test "handles empty list" do
      # This should fail at validation stage due to model validation
      assert {:error, _error} = Embedding.embed("openai:text-embedding-3-small", [])
    end

    test "rejects non-embedding models" do
      assert {:error, error} = Embedding.embed("openai:gpt-4o", ["Hello"])
      assert Exception.message(error) =~ "does not support embedding operations"
    end
  end

  describe "error handling" do
    test "validates input parameters" do
      assert {:error, _} = Embedding.embed("invalid:model", "text")
      assert {:error, _} = Embedding.embed("invalid:model", ["text"])
    end

    test "rejects empty text input" do
      assert {:error, error} = Embedding.embed("openai:text-embedding-3-small", "")
      assert Exception.message(error) =~ "text: cannot be empty"
    end

    test "rejects empty text lists" do
      assert {:error, error} = Embedding.embed("openai:text-embedding-3-small", [])
      assert Exception.message(error) =~ "texts: cannot be empty"
    end

    test "returns api request errors for non-success responses" do
      Req.Test.stub(__MODULE__.EmbeddingHTTPError, fn conn ->
        conn
        |> Plug.Conn.put_status(422)
        |> Req.Test.json(%{"error" => %{"message" => "invalid request"}})
      end)

      assert {:error, %ReqLLM.Error.API.Request{status: 422, response_body: body}} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 "Hello",
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__.EmbeddingHTTPError}]
               )

      assert body == %{"error" => %{"message" => "invalid request"}}
    end

    test "returns parse errors for malformed single embedding responses" do
      Req.Test.stub(__MODULE__.InvalidSingleEmbedding, fn conn ->
        Req.Test.json(conn, %{"data" => [%{"not_embedding" => [0.1, 0.2]}]})
      end)

      assert {:error, %ReqLLM.Error.API.Response{reason: "Invalid embedding response format"}} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 "Hello",
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__.InvalidSingleEmbedding}]
               )
    end

    test "returns parse errors for malformed batch embedding responses" do
      Req.Test.stub(__MODULE__.InvalidBatchEmbedding, fn conn ->
        Req.Test.json(conn, %{"data" => %{"embedding" => [0.1, 0.2]}})
      end)

      assert {:error, %ReqLLM.Error.API.Response{reason: "Invalid embedding response format"}} =
               Embedding.embed(
                 "openai:text-embedding-3-small",
                 ["Hello", "World"],
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__.InvalidBatchEmbedding}]
               )
    end

    test "ensures function exists with correct arity" do
      assert function_exported?(Embedding, :embed, 3)
      assert function_exported?(Embedding, :validate_model, 1)
      assert function_exported?(Embedding, :supported_models, 0)
      assert function_exported?(Embedding, :schema, 0)
    end
  end

  describe "schema validation" do
    test "embedding schema includes required options" do
      schema = Embedding.schema()

      assert is_struct(schema, NimbleOptions)

      # Check that key embedding options are supported by checking the documentation
      docs = NimbleOptions.docs(schema)

      assert docs =~ "dimensions"
      assert docs =~ "encoding_format"
      assert docs =~ "user"
    end

    test "validates options correctly" do
      # Invalid dimensions should fail at validation stage
      assert {:error, error} =
               Embedding.embed("openai:text-embedding-3-small", "Hello", dimensions: -1)

      # The error gets wrapped in Unknown, so we need to check the wrapped error
      assert %ReqLLM.Error.Unknown.Unknown{} = error
      assert %NimbleOptions.ValidationError{} = error.error
    end
  end

  describe "integration with ReqLLM.Model" do
    test "works with ReqLLM.model/1" do
      {:ok, model} = ReqLLM.model("openai:text-embedding-3-small")

      # Should validate successfully
      case Embedding.validate_model(model) do
        {:ok, validated_model} ->
          assert validated_model.provider == :openai
          assert validated_model.model == "text-embedding-3-small"

        {:error, _} ->
          # Provider not available in test environment
          :ok
      end
    end
  end
end

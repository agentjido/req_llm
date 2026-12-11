defmodule ReqLLM.Providers.GoogleVertex.OCRTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.GoogleVertex
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime

  @model_spec %{provider: :google_vertex, id: "mistral-ocr-2505"}

  @base_opts [
    access_token: "test-token",
    project_id: "test-project",
    region: "us-central1"
  ]

  describe "prepare_request(:ocr, ...)" do
    test "builds correct rawPredict endpoint URL" do
      {:ok, request} = GoogleVertex.prepare_request(:ocr, @model_spec, "Hello world", @base_opts)

      url = Request.build_url(request)

      assert url =~
               "us-central1-aiplatform.googleapis.com/v1/projects/test-project/locations/us-central1/publishers/mistralai/models/mistral-ocr-2505:rawPredict"
    end

    test "formats OCR body for Mistral OCR" do
      {:ok, request} = GoogleVertex.prepare_request(:ocr, @model_spec, "Hello world", @base_opts)

      body = request.options[:json]

      assert body.model == "mistral-ocr-2505"
      assert body.document.type == "document_url"
      assert body.document.document_url =~ "data:application/pdf;base64,"
      assert body.include_image_base64 == true
    end

    test "attaches fixture metadata when fixture is provided" do
      {:ok, request} =
        GoogleVertex.prepare_request(
          :ocr,
          @model_spec,
          "Hello world",
          @base_opts ++ [fixture: "ocr-basic"]
        )

      assert Request.get_private(request, :fixture) == "ocr-basic"
    end

    test "attaches correlated OCR telemetry without retaining document content" do
      document = "private-document-content"
      transport_secret = "private-transport-secret"

      opts =
        @base_opts ++
          [
            pages: [2, 4],
            document_type: "image/png",
            telemetry: [payloads: :raw],
            http_options: [headers: [{"x-api-key", transport_secret}]]
          ]

      {:ok, model} = ReqLLM.model(@model_spec)

      {:ok, plan} =
        RequestPlan.from_input(
          %RequestPlan.Input{
            operation: :ocr,
            model: model,
            input: document,
            options: opts
          },
          GoogleVertex,
          :finch
        )

      {:ok, request} = Runtime.prepare(plan, document)

      assert Request.get_header(request, "x-api-key") == transport_secret
      assert is_list(request.before_attempt) and request.before_attempt != []

      context = ReqLLM.Telemetry.request_context(request)

      assert context.operation == :ocr

      assert context.request_summary == %{
               document_bytes: byte_size(document),
               document_type: "image/png",
               include_images: true,
               page_count: 2
             }

      assert context.request_payload == context.request_summary
      refute Keyword.has_key?(context.original_opts, :http_options)

      refute inspect(context) =~ document
      refute inspect(context) =~ transport_secret
      refute inspect(context) =~ "test-token"
      refute inspect(context) =~ "test-project"
    end

    test "rejects non-OCR models" do
      assert {:error, error} =
               GoogleVertex.prepare_request(
                 :ocr,
                 "google_vertex:gemini-2.5-flash",
                 "Hello world",
                 @base_opts
               )

      assert Exception.message(error) =~ "does not support OCR operations"
    end
  end
end

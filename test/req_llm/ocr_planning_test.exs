defmodule ReqLLM.OCRPlanningTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  setup do
    model = %{provider: :google_vertex, id: "mistral-ocr-2505"}

    opts = [
      provider_options: [
        access_token: "test-token",
        project_id: "test-project",
        region: "us-central1"
      ],
      http_options: [adapter: {ReqLLM.HTTP.Test, __MODULE__}],
      max_retries: 0
    ]

    %{model: model, opts: opts}
  end

  test "returns the OCR result shape through the planning input", %{model: model, opts: opts} do
    ReqLLM.HTTP.Test.stub(__MODULE__, fn _req ->
      ReqLLM.HTTP.Test.json(%{"pages" => [%{"index" => 0, "markdown" => "Only"}]})
    end)

    assert {:ok, %{markdown: "Only", pages: [%{index: 0, markdown: "Only", images: []}]}} =
             ReqLLM.ocr(model, "document", opts)
  end

  test "returns the model resolution error for an unknown model", %{opts: opts} do
    unknown = "nonexistent_provider:no-such-model"
    {:error, expected} = ReqLLM.model(unknown)

    assert {:error, ^expected} = ReqLLM.ocr(unknown, "document", opts)
  end
end

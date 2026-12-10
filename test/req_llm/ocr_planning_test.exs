defmodule ReqLLM.OCRPlanningTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  setup do
    model = %{provider: :google_vertex, id: "mistral-ocr-2505"}

    opts = [
      provider_options: [
        access_token: "test-token",
        project_id: "test-project",
        region: "us-central1"
      ],
      req_http_options: [plug: {Req.Test, __MODULE__}],
      max_retries: 0
    ]

    %{model: model, opts: opts}
  end

  test "returns the OCR result shape through the planning input", %{model: model, opts: opts} do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"pages":[{"index":0,"markdown":"Only"}]}))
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

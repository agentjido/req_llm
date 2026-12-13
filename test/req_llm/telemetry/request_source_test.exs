defmodule ReqLLM.Telemetry.RequestSourceTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Telemetry.RequestSource

  test "V1 dispatch stays extensible and uses the same URL policy for fixture and HTTP sources" do
    assert RequestSource.__protocol__(:functions) == [server: 1]
    assert RequestSource.server(%{url: "https://unknown.invalid/private"}) == %{}
    assert RequestSource.server(Request.new([])) == %{}
    assert RequestSource.server(%URI{}) == %{}
    assert RequestSource.server(%ReqLLM.Streaming.Fixtures.HTTPContext{}) == %{}
    url = "https://example.org/projects/private-key/file?q=secret"
    fixture = %ReqLLM.Streaming.Fixtures.HTTPContext{url: url}
    assert RequestSource.server(fixture) == RequestSource.server(Request.new(url: url))
    assert RequestSource.server(fixture).path == "/projects/{project_id}/file"
  end

  test "redacts Google Cloud project identifiers from server paths" do
    url =
      "https://us-central1-aiplatform.googleapis.com/v1/projects/private-project" <>
        "/locations/us-central1/publishers/mistralai/models/mistral-ocr-2505:rawPredict"

    request = Request.new(url: url)

    assert RequestSource.server(request) == %{
             address: "us-central1-aiplatform.googleapis.com",
             port: 443,
             path:
               "/v1/projects/{project_id}/locations/us-central1" <>
                 "/publishers/mistralai/models/mistral-ocr-2505:rawPredict"
           }
  end

  test "preserves static provider paths" do
    request = Request.new(url: "https://api.openai.com/v1/chat/completions")

    assert RequestSource.server(request) == %{
             address: "api.openai.com",
             port: 443,
             path: "/v1/chat/completions"
           }
  end
end

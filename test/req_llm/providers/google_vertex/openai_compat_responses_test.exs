defmodule ReqLLM.Providers.GoogleVertex.OpenAICompatResponsesTest do
  @moduledoc """
  Vertex AI OpenAI-compatible (MaaS) responses decoded through the full request path.
  """

  use ExUnit.Case, async: true

  @model "google_vertex:zai-org/glm-4.7-maas"
  @vertex_opts [access_token: "fake-token", project_id: "proj", region: "us-central1"]

  test "a response wrapped in a one-element list decodes like the bare object" do
    body = [
      %{
        "id" => "chatcmpl-1",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Wrapped hello"},
            "finish_reason" => "stop"
          }
        ]
      }
    ]

    assert {:ok, response} = ReqLLM.generate_text(@model, "Hi", opts(200, body))
    assert ReqLLM.Response.text(response) == "Wrapped hello"
    assert response.finish_reason == :stop
  end

  test "generate_object reads the object from the structured_output tool call" do
    body = %{
      "id" => "chatcmpl-2",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call_1",
                "type" => "function",
                "function" => %{
                  "name" => "structured_output",
                  "arguments" => ~s({"city":"Oslo","temp":4})
                }
              }
            ]
          },
          "finish_reason" => "tool_calls"
        }
      ]
    }

    schema = [city: [type: :string, required: true], temp: [type: :integer]]

    assert {:ok, response} = ReqLLM.generate_object(@model, "Weather?", schema, opts(200, body))
    assert ReqLLM.Response.object(response) == %{"city" => "Oslo", "temp" => 4}
  end

  test "an error object with only a numeric code reports that code" do
    assert {:error, %ReqLLM.Error.API.Request{status: 429, reason: reason}} =
             ReqLLM.generate_text(@model, "Hi", opts(200, %{"error" => %{"code" => 429}}))

    assert reason == "API error (code: 429)"
  end

  defp opts(status, body) do
    plug = fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end

    @vertex_opts ++ [req_http_options: [plug: plug], max_retries: 0]
  end
end

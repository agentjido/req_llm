defmodule ReqLLM.Providers.GoogleVertex.DecisionsTest do
  @moduledoc """
  Gemini Decisions on Vertex AI: the Gemini API's request and response, posted
  to a location's `decisions` resource with Vertex authentication.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Message.ContentPart

  @model %{
    provider: :google_vertex,
    id: "gemini-decision-2",
    capabilities: %{chat: false, evaluate: true},
    cost: %{input: 0.1, output: 0.0},
    execution: %{
      evaluate: %{
        supported: true,
        family: "google_decisions",
        wire_protocol: "google_decisions",
        transport: "http",
        path: "/decisions",
        provider_model_id: "gemini-decision-2"
      }
    }
  }

  @questions %{
    damaged: %{type: :boolean, instructions: "Is the item damaged?"},
    team: %{
      type: :choice,
      instructions: "Which team should handle this?",
      criteria: %{billing: "Payment problems", support: "Product problems"}
    }
  }

  @env_vars [
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_CLOUD_PROJECT",
    "GOOGLE_CLOUD_REGION"
  ]

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)
  end

  test "posts to the multi-region decisions resource with a bearer token" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.host == "aiplatform.us.rep.googleapis.com"
      assert conn.request_path == "/v1beta1/projects/test-project/locations/us/decisions"
      assert conn.query_string == ""
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer test-token"]
      assert Plug.Conn.get_req_header(conn, "x-goog-api-key") == []
      assert conn.body_params["model"] == "gemini-decision-2"
      assert conn.body_params["input"] == "My mug arrived broken"
      assert conn.body_params["questions"]["damaged"]["type"] == "noul"
      assert Enum.sort(Map.keys(conn.body_params)) == ["input", "model", "questions"]
      Req.Test.json(conn, response_body())
    end)

    assert {:ok, result} =
             ReqLLM.evaluate(@model, "My mug arrived broken", @questions, options(region: "us"))

    assert result.model == "gemini-decision-2"

    assert result.object["damaged"] == %{
             "type" => "boolean",
             "probability" => 0.95,
             "confidence" => 0.95
           }

    assert result.object["team"]["choice"] == "support"
    assert result.provider_meta.provider == :google_vertex
    assert result.usage.input_tokens == 100
    assert result.usage.output_tokens == 0
  end

  test "defaults to the global endpoint" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "aiplatform.googleapis.com"
      assert conn.request_path == "/v1beta1/projects/test-project/locations/global/decisions"
      Req.Test.json(conn, response_body())
    end)

    assert {:ok, _result} = ReqLLM.evaluate(@model, "text", @questions, options())
  end

  test "posts to the EU multi-region endpoint with the given project and token" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "aiplatform.eu.rep.googleapis.com"
      assert conn.request_path == "/v1beta1/projects/other-project/locations/eu/decisions"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer other-token"]
      Req.Test.json(conn, response_body())
    end)

    credentials = [access_token: "other-token", project_id: "other-project", region: "eu"]
    string_keys = Map.new(credentials, fn {key, value} -> {Atom.to_string(key), value} end)

    for provider_options <- [credentials, Map.new(credentials), string_keys] do
      assert {:ok, _result} =
               ReqLLM.evaluate(@model, "text", @questions,
                 provider_options: provider_options,
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )
    end
  end

  test "sends a user context's PDF and image parts as inline media blocks" do
    context =
      ReqLLM.Context.new([
        ReqLLM.Context.user([
          ContentPart.text("Classify this upload."),
          ContentPart.file("pdf-bytes", "upload.pdf", "application/pdf"),
          ContentPart.image(<<0, 1, 2>>, "image/png")
        ])
      ])

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.body_params["input"] == [
               %{"type" => "text", "text" => "Classify this upload."},
               %{
                 "type" => "document",
                 "data" => Base.encode64("pdf-bytes"),
                 "mime_type" => "application/pdf"
               },
               %{"type" => "image", "data" => "AAEC", "mime_type" => "image/png"}
             ]

      Req.Test.json(conn, response_body())
    end)

    assert {:ok, _result} = ReqLLM.evaluate(@model, context, @questions, options())
  end

  test "returns a provider error for a non-2xx response" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{"error" => %{"status" => "FAILED_PRECONDITION"}})
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 400}} =
             ReqLLM.evaluate(@model, "text", @questions, options(max_retries: 0))
  end

  test "returns a structured error without a project, before HTTP" do
    opts = [
      provider_options: [access_token: "test-token"],
      req_http_options: [adapter: fn _ -> flunk("HTTP must not run") end]
    ]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: reason}} =
             ReqLLM.evaluate(@model, "text", @questions, opts)

    assert reason =~ "project ID required"
  end

  test "refuses a model whose evaluation protocol is not Gemini Decisions" do
    model = put_in(@model, [:execution, :evaluate, :family], "openai_decisions")
    model = put_in(model, [:execution, :evaluate, :wire_protocol], "openai_decisions")

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             ReqLLM.evaluate(model, "text", @questions, options())
  end

  defp options(extra \\ []) do
    {provider_extra, extra} = Keyword.split(extra, [:region])

    [
      provider_options:
        Keyword.merge([access_token: "test-token", project_id: "test-project"], provider_extra),
      req_http_options: [plug: {Req.Test, __MODULE__}]
    ] ++ extra
  end

  defp response_body do
    %{
      "answers" => %{
        "damaged" => %{"type" => "noul", "noul" => 0.95, "confidence" => 0.95},
        "team" => %{
          "type" => "choice",
          "choice" => "support",
          "probabilities" => %{"billing" => 0.1, "support" => 0.9},
          "confidence" => 0.9
        }
      },
      "usage" => %{
        "total_input_tokens" => 100,
        "total_output_tokens" => 0,
        "total_tokens" => 100,
        "input_tokens_by_modality" => [%{"modality" => "text", "tokens" => 100}]
      }
    }
  end
end

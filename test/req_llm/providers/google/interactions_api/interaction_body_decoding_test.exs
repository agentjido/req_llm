defmodule ReqLLM.Providers.Google.InteractionsAPI.InteractionBodyDecodingTest do
  @moduledoc """
  Decoding of stored Interaction bodies returned by `InteractionsAPI.get/2`.
  """

  use ExUnit.Case, async: true

  import ReqLLM.Test.Google.InteractionsAPIHelpers, only: [inline_json_plug: 1]

  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.Google.InteractionsAPI

  @api_key "test-google-key"

  test "function calls without an id get a stable id derived from the interaction" do
    response =
      get!(%{
        "id" => "int_1",
        "status" => "requires_action",
        "steps" => [
          %{"type" => "user_input", "content" => [%{"type" => "text", "text" => "Hi"}]},
          %{
            "type" => "function_call",
            "id" => "",
            "name" => "lookup",
            "arguments" => %{"q" => 1}
          },
          %{"type" => "function_call", "id" => "fc_named"}
        ]
      })

    assert response.finish_reason == :tool_calls
    assert [call] = response.message.tool_calls
    assert call.id == "call_int_1_1"
    assert ReqLLM.ToolCall.name(call) == "lookup"
  end

  test "thought summaries accept untyped text items and ignore other items" do
    response =
      get!(%{
        "id" => "int_1",
        "status" => "completed",
        "steps" => [
          %{
            "type" => "thought",
            "summary" => [
              %{"text" => "First. "},
              %{"type" => "image"},
              %{"type" => "text", "text" => "Second."}
            ]
          },
          %{"no_type" => true},
          %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Answer"}]}
        ]
      })

    assert ReqLLM.Response.thinking(response) == "First. Second."
    assert ReqLLM.Response.text(response) == "Answer"
  end

  test "media items decode by kind with per-type default mime types" do
    response =
      get!(%{
        "id" => "int_1",
        "status" => "completed",
        "steps" => [
          %{
            "type" => "model_output",
            "content" => [
              %{"type" => "video", "data" => Base.encode64("mp4")},
              %{"type" => "document", "data" => Base.encode64("pdf")},
              %{"type" => "audio"},
              "stray"
            ]
          }
        ]
      })

    assert [video, document, audio_block] = response.message.content
    assert %ContentPart{type: :file, data: "mp4", media_type: "video/mp4"} = video
    assert %ContentPart{type: :file, data: "pdf", media_type: "application/pdf"} = document
    assert %ContentPart{type: :provider_block, data: %{"type" => "audio"}} = audio_block
  end

  test "an unrecognized status maps to an unknown finish reason" do
    assert get!(%{"id" => "int_1", "status" => "paused", "steps" => []}).finish_reason ==
             :unknown
  end

  test "repeated built-in tool calls are counted per tool" do
    response =
      get!(%{
        "id" => "int_1",
        "status" => "completed",
        "usage" => %{"total_input_tokens" => 3, "total_output_tokens" => 2},
        "steps" => [
          %{"type" => "code_execution_call", "id" => "c1", "arguments" => %{"code" => "1"}},
          %{"type" => "code_execution_call", "id" => "c2", "arguments" => %{"code" => "2"}},
          %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Done"}]}
        ]
      })

    assert %{code_execution: %{count: 2, unit: :call}} = response.usage.tool_usage
  end

  test "a failed interaction reports a generic reason when the body has no message" do
    assert {:error, %ResponseError{reason: "Google Interaction failed"}} =
             InteractionsAPI.wait("int_1", opts(%{"id" => "int_1", "status" => "failed"}))
  end

  describe "extract_usage/2" do
    test "returns usage already on a response and rejects bodies without usage" do
      {:ok, model} = ReqLLM.model("google:gemini-4-hydrogen")
      usage = %{input_tokens: 1, output_tokens: 2}

      response = %ReqLLM.Response{
        id: "int_1",
        model: "gemini-4-hydrogen",
        context: ReqLLM.Context.new([]),
        usage: usage
      }

      assert {:ok, ^usage} = InteractionsAPI.extract_usage(response, model)
      assert {:error, :no_usage_found} = InteractionsAPI.extract_usage(%{"usage" => %{}}, model)
      refute InteractionsAPI.interactions_usage_body?(%{"usage" => %{}})
    end

    test "Google.extract_usage reads Interactions usage bodies" do
      {:ok, model} = ReqLLM.model("google:gemini-4-hydrogen")

      assert {:ok, %{input_tokens: 4, output_tokens: 6, total_tokens: 10}} =
               Google.extract_usage(
                 %{
                   "object" => "interaction",
                   "usage" => %{
                     "total_input_tokens" => 4,
                     "total_output_tokens" => 6,
                     "total_tokens" => 10
                   }
                 },
                 model
               )
    end
  end

  defp get!(body) do
    {:ok, response} = InteractionsAPI.get("int_1", opts(body))
    response
  end

  defp opts(body) do
    [
      api_key: @api_key,
      poll_interval: 1,
      timeout: 1_000,
      req_http_options: [plug: inline_json_plug(fn _ -> {200, body} end), retry: false]
    ]
  end
end

defmodule Provider.OpenAI.ResponsesAPI.OutputDecodingTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.OpenAI.ResponsesAPIHelpers, only: [build_response: 2]

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  describe "finish reasons of incomplete responses" do
    test "map each incomplete reason to its canonical finish reason" do
      for {reason, expected} <- [
            {"stop", :stop},
            {"max_tokens", :length},
            {"max_output_tokens", :length},
            {"tool_calls", :tool_calls},
            {"content_filter", :content_filter},
            {"server_overloaded", :error}
          ] do
        body =
          base_body(%{
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => reason},
            "output_text" => "Partial"
          })

        assert decode(body).finish_reason == expected
      end
    end

    test "treats a response without a recognised status as stopped" do
      assert decode(base_body(%{"status" => "queued", "output_text" => "Hi"})).finish_reason ==
               :stop
    end
  end

  describe "message text" do
    test "reads text carried in a content field" do
      body =
        base_body(%{
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "content" => "From content"}]
            }
          ]
        })

      assert ReqLLM.Response.text(decode(body)) == "From content"
    end

    test "keeps direct output_text items after phased messages" do
      body =
        base_body(%{
          "output" => [
            %{
              "type" => "message",
              "phase" => "final_answer",
              "content" => [%{"type" => "output_text", "text" => "Answer."}]
            },
            %{"type" => "output_text", "text" => " Appendix."}
          ]
        })

      assert decode(body).message.content == [
               ContentPart.text("Answer.", %{phase: "final_answer"}),
               ContentPart.text(" Appendix.")
             ]
    end

    test "records no phase metadata when phased messages carry no text" do
      body =
        base_body(%{
          "output" => [
            %{"type" => "message", "phase" => "commentary", "content" => []},
            %{"type" => "message", "phase" => "final_answer", "content" => [%{"type" => "x"}]}
          ]
        })

      metadata = decode(body).message.metadata
      refute Map.has_key?(metadata, :phase)
      refute Map.has_key?(metadata, :phase_items)
    end
  end

  describe "structured output extraction" do
    setup do
      {:ok, schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])
      {:ok, schema: schema}
    end

    test "reports text that is not JSON as invalid", %{schema: schema} do
      response = decode_object(%{"output_text" => "not json"}, schema)

      assert response.object == nil
      assert response.provider_meta[:object_parse_error] == :invalid_json
    end

    test "reports a JSON value that is not an object", %{schema: schema} do
      response = decode_object(%{"output_text" => ~s(["Ada"])}, schema)

      assert response.object == nil
      assert response.provider_meta[:object_parse_error] == :not_an_object
    end

    test "reports keys the schema does not know", %{schema: schema} do
      key = "unknown_key_#{System.unique_integer([:positive])}"
      response = decode_object(%{"output_text" => Jason.encode!(%{key => 1})}, schema)

      assert response.object == nil
      assert response.provider_meta[:object_parse_error] == :invalid_keys
    end

    test "returns no object and no error when the model produced nothing", %{schema: schema} do
      response = decode_object(%{"output" => []}, schema)

      assert response.object == nil
      refute Map.has_key?(response.provider_meta, :object_parse_error)
    end

    test "passes JSON Schema objects through without keyword validation" do
      schema = %{schema: %{"type" => "object"}, compiled: nil}
      response = decode_object(%{"output_text" => ~s({"anything":true})}, schema)

      assert response.object == %{"anything" => true}
    end

    test "accepts objects when the schema carries no compiled validator" do
      response =
        decode_object(%{"output_text" => ~s({"anything":true})}, %{schema: %{"type" => "object"}})

      assert response.object == %{"anything" => true}
    end
  end

  defp base_body(fields) do
    Map.merge(
      %{
        "id" => "resp_1",
        "model" => "gpt-5",
        "status" => "completed",
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      },
      fields
    )
  end

  defp decode(body) do
    {_req, resp} = ResponsesAPI.decode_response(build_response(200, body))
    resp.body
  end

  defp decode_object(fields, compiled_schema) do
    {req, resp} = build_response(200, base_body(fields))

    req = %{
      req
      | options: Map.merge(req.options, %{operation: :object, compiled_schema: compiled_schema})
    }

    {_req, decoded} = ResponsesAPI.decode_response({req, resp})
    decoded.body
  end
end

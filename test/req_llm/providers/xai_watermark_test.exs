defmodule ReqLLM.Providers.XAIWatermarkTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [http_request: 1, http_response: 3]

  alias ReqLLM.Context
  alias ReqLLM.Providers.XAI
  alias ReqLLM.Providers.XAI.ResponseBuilder
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk

  describe "buffered response metadata" do
    test "normalizes the Chat Completions header and projects it to call metadata" do
      assert {:ok, decoded} =
               XAI.decode_response(
                 request(:chat),
                 http_response(200, chat_body(), [{"X-Watermark", "true"}])
               )

      assert decoded.provider_meta[:watermarked] == true
      assert Response.call_metadata(decoded).provider_metadata[:watermarked] == true
      refute Map.has_key?(decoded.provider_meta, :headers)
      refute Map.has_key?(decoded.provider_meta, "headers")
    end

    test "normalizes the Responses API header" do
      assert {:ok, decoded} =
               XAI.decode_response(
                 request(:responses),
                 http_response(200, responses_body(), [{"x-watermark", "true"}])
               )

      assert decoded.provider_meta[:watermarked] == true
      assert Response.call_metadata(decoded).provider_metadata[:watermarked] == true
    end

    test "preserves explicit false" do
      assert {:ok, decoded} =
               XAI.decode_response(
                 request(:chat),
                 http_response(200, chat_body(), [{"x-watermark", " false "}])
               )

      assert Map.fetch!(decoded.provider_meta, :watermarked) == false

      assert Map.fetch!(Response.call_metadata(decoded).provider_metadata, :watermarked) ==
               false
    end

    test "omits missing, unrecognized, and conflicting values" do
      for headers <- [
            [],
            [{"x-watermark", "unknown"}],
            [{"x-watermark", "true"}, {"X-Watermark", "false"}]
          ] do
        assert {:ok, decoded} =
                 XAI.decode_response(
                   request(:chat),
                   http_response(200, chat_body(), headers)
                 )

        refute Map.has_key?(decoded.provider_meta, :watermarked)
      end
    end
  end

  describe "streamed response materialization" do
    test "uses the xAI adapter without exposing raw headers" do
      model = model()

      assert ReqLLM.Provider.ResponseBuilder.for_model(model) == ResponseBuilder

      assert {:ok, response} =
               ResponseBuilder.build_response(
                 [StreamChunk.text("hello")],
                 %{
                   response_id: "resp_stream",
                   response_model: model.id,
                   finish_reason: :stop,
                   headers: [{"X-Watermark", "true"}, {"x-trace", "private"}]
                 },
                 context: Context.new(),
                 model: model
               )

      assert response.provider_meta == %{watermarked: true}
      assert Response.call_metadata(response).provider_metadata == %{watermarked: true}
    end
  end

  defp request(api_type) do
    model = model()

    http_request(
      private: %{
        model: model,
        req_llm_model: model,
        context: Context.new(),
        operation: :chat,
        stream: false,
        xai_api_type: api_type
      }
    )
  end

  defp model, do: ReqLLM.model!("xai:grok-4.3")

  defp chat_body do
    %{
      "id" => "chat_123",
      "model" => "grok-4.3",
      "choices" => [
        %{
          "finish_reason" => "stop",
          "message" => %{"role" => "assistant", "content" => "hello"}
        }
      ],
      "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
    }
  end

  defp responses_body do
    %{
      "id" => "resp_123",
      "model" => "grok-4.3",
      "status" => "completed",
      "output" => [
        %{
          "id" => "msg_123",
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => [
            %{"type" => "output_text", "text" => "hello", "annotations" => []}
          ]
        }
      ],
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
    }
  end
end

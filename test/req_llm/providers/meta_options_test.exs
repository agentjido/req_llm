defmodule ReqLLM.Providers.MetaOptionsTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Meta, async: true

  alias ReqLLM.Providers.Meta

  defp meta_model, do: ReqLLM.model!("meta:muse-spark-1.1")

  describe "translate_options reasoning_effort" do
    test "drops :default and forwards custom string efforts unchanged" do
      {translated, []} = Meta.translate_options(:chat, meta_model(), reasoning_effort: :default)
      refute Keyword.has_key?(translated, :reasoning_effort)

      {translated, []} = Meta.translate_options(:chat, meta_model(), reasoning_effort: "ultra")
      assert translated[:reasoning_effort] == "ultra"
    end
  end

  describe "object requests" do
    test "keyword provider_options get the JSON schema format and serial tool calls" do
      {:ok, compiled_schema} = ReqLLM.Schema.compile(city: [type: :string, required: true])

      {:ok, request} =
        Meta.prepare_request(:object, meta_model(), "Pick a city",
          compiled_schema: compiled_schema,
          provider_options: [store: true]
        )

      body = request |> Meta.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert body["text"]["format"]["type"] == "json_schema"
      assert body["text"]["format"]["schema"]["required"] == ["city"]
      assert body["parallel_tool_calls"] == false
      assert body["store"] == true
    end
  end

  describe "response decoding" do
    test "non-200 responses become Meta Model API errors" do
      body = %{"error" => %{"message" => "quota exceeded"}}

      {_request, error} =
        Meta.decode_response({Req.new(), %Req.Response{status: 429, body: body}})

      assert %ReqLLM.Error.API.Response{
               reason: "Meta Model API error",
               status: 429,
               response_body: ^body
             } = error
    end

    test "stateful stream decoding threads the Responses state" do
      event = %{
        data: %{"type" => "response.output_text.delta", "delta" => "Hello"}
      }

      state = Meta.init_stream_state()

      assert {[%ReqLLM.StreamChunk{type: :content, text: "Hello"}], _state} =
               Meta.decode_stream_event(event, meta_model(), state)
    end
  end
end

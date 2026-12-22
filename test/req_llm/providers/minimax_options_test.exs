defmodule ReqLLM.Providers.MinimaxOptionsTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Minimax, async: true

  alias ReqLLM.Context
  alias ReqLLM.Providers.Minimax

  defp model(attrs \\ []) do
    struct!(
      %LLMDB.Model{
        id: "MiniMax-M2.7",
        model: "MiniMax-M2.7",
        provider_model_id: "MiniMax-M2.7",
        provider: :minimax,
        family: "minimax-m2",
        capabilities: %{chat: true},
        limits: %{context: 204_800, output: 2048},
        extra: %{wire: %{protocol: "openai_chat"}}
      },
      attrs
    )
  end

  defp video_model do
    model(
      id: "MiniMax-H3",
      model: "MiniMax-H3",
      provider_model_id: "MiniMax-H3",
      capabilities: %{video: true}
    )
  end

  describe "unsupported operations" do
    test "transcription and speech are rejected with the supported list" do
      for operation <- [:transcription, :speech] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
                 Minimax.prepare_request(operation, model(), "input", [])

        assert parameter =~
                 "operation: #{inspect(operation)} not supported by ReqLLM.Providers.Minimax"
      end
    end
  end

  describe "video content validation" do
    test "rejects content that is not a keyword list" do
      for content <- ["A cat surfing", ["A cat", "surfing"], %{prompt: "A cat"}] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
                 Minimax.prepare_request(:video, video_model(), content, api_key: "k")

        assert parameter == "video content must be a keyword list with a :prompt"
      end
    end

    test "passes video query, retrieve and upload options through untouched" do
      opts = [task_id: "task-1", file_id: "file-1", max_tokens: 10]

      for operation <- [:video, :video_query, :video_retrieve, :video_upload] do
        assert Minimax.translate_options(operation, video_model(), opts) == {opts, []}
      end
    end
  end

  describe "token limits" do
    test "only chat and object defaults are capped" do
      assert Minimax.normalize_max_tokens_default(:chat, model(), 500_000) == 131_072
      assert Minimax.normalize_max_tokens_default(:image, model(), 500_000) == 500_000
    end

    test "an explicit max_completion_tokens wins over max_tokens" do
      {opts, _warnings} =
        Minimax.translate_options(:chat, model(), max_tokens: 100, max_completion_tokens: 50)

      assert opts[:max_completion_tokens] == 50
      refute Keyword.has_key?(opts, :max_tokens)
    end
  end

  describe "reasoning_effort levels" do
    test "removes an effort the model does not list" do
      tuned =
        model(
          id: "MiniMax-Tuned",
          provider_model_id: "MiniMax-Tuned",
          capabilities: %{
            chat: true,
            reasoning: %{enabled: true, effort: %{supported: true, values: ["low", "high"]}}
          }
        )

      {opts, warnings} = Minimax.translate_options(:chat, tuned, reasoning_effort: :medium)

      refute Keyword.has_key?(opts, :reasoning_effort)

      assert warnings == [
               "MiniMax-Tuned does not support reasoning_effort :medium; the option was removed from the request."
             ]
    end

    test "reads effort values from atom-keyed reasoning_options metadata" do
      tuned =
        model(
          extra: %{
            reasoning_options: [
              %{"type" => "toggle", "values" => [true, false]},
              %{type: "effort", values: ["low", "high"]}
            ]
          }
        )

      {opts, []} = Minimax.translate_options(:chat, tuned, reasoning_effort: :high)

      assert opts[:reasoning_effort] == :high
    end
  end

  describe "chat decoding" do
    test "non-200 responses use the default API error" do
      req = %Req.Request{
        options: [context: Context.new([Context.user("hi")]), model: "MiniMax-M2.7"]
      }

      body = %{"error" => %{"message" => "rate limited"}}

      {_req, error} =
        Minimax.decode_response(
          {req, %Req.Response{status: 429, headers: %{"retry-after" => ["3"]}, body: body}}
        )

      assert %ReqLLM.Error.API.Response{status: 429, response_body: ^body} = error
      assert error.headers == %{"retry-after" => ["3"]}
    end

    test "an empty reasoning_details list leaves the message without details" do
      req = %Req.Request{
        options: [context: Context.new([Context.user("hi")]), model: "MiniMax-M2.7"]
      }

      body = %{
        "id" => "chat-1",
        "model" => "MiniMax-M2.7",
        "choices" => [
          %{
            "index" => 0,
            "finish_reason" => "stop",
            "message" => %{"role" => "assistant", "content" => "Hello", "reasoning_details" => []}
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      }

      {_req, resp} = Minimax.decode_response({req, %Req.Response{status: 200, body: body}})

      assert resp.body.message.reasoning_details == nil
      assert ReqLLM.Response.text(resp.body) == "Hello"
    end

    test "usage stream chunks pass through without reasoning normalization" do
      event = %{
        data: %{
          "choices" => [],
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 4, "total_tokens" => 7}
        }
      }

      assert [%ReqLLM.StreamChunk{type: :meta, metadata: metadata}] =
               Minimax.decode_stream_event(event, model())

      assert metadata.usage.input_tokens == 3
      refute Map.has_key?(metadata, :reasoning_details)
    end
  end

  describe "reasoning_details given as plain maps" do
    test "atom- and string-keyed MiniMax maps are encoded to the wire shape" do
      assistant =
        Context.assistant("Answer")
        |> Map.put(:reasoning_details, [
          %{
            provider: :minimax,
            text: "Atom thinking",
            signature: "rs-1",
            index: 0,
            provider_data: %{type: "reasoning.text"}
          },
          %{"provider" => "minimax", "text" => "String thinking", "provider_data" => "opaque"},
          %{"type" => "reasoning.encrypted", "data" => "xyz"}
        ])

      context = Context.new([Context.user("Q"), assistant, Context.user("Next")])

      body =
        %Req.Request{options: [context: context, model: "MiniMax-M2.7", stream: false]}
        |> Minimax.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert Enum.at(body["messages"], 1)["reasoning_details"] == [
               %{
                 "type" => "reasoning.text",
                 "id" => "rs-1",
                 "format" => "minimax-response-v1",
                 "index" => 0,
                 "text" => "Atom thinking"
               },
               %{
                 "type" => "reasoning.text",
                 "format" => "minimax-response-v1",
                 "index" => 0,
                 "text" => "String thinking"
               },
               %{"type" => "reasoning.encrypted", "data" => "xyz"}
             ]
    end
  end
end

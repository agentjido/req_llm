defmodule ReqLLM.Providers.Minimax.VideoAPITest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Minimax.VideoAPI
  alias ReqLLM.Video.Task

  defp request(operation, extra \\ []) do
    Req.new(url: VideoAPI.path())
    |> Req.Request.register_options([
      :model,
      :content,
      :duration,
      :resolution,
      :ratio,
      :callback_url,
      :operation,
      :task_id
    ])
    |> Req.Request.merge_options([model: "MiniMax-H3", operation: operation] ++ extra)
  end

  defp decode(operation, status, body) do
    {_req, result} =
      VideoAPI.decode_response({request(operation), %Req.Response{status: status, body: body}})

    case result do
      %Req.Response{body: decoded} -> decoded
      error -> error
    end
  end

  describe "encode_body" do
    test "converts atom options to strings and drops values of the wrong type" do
      body =
        request(:video,
          content: [prompt: "Waves"],
          resolution: :"1080P",
          ratio: 16,
          duration: "5",
          callback_url: "https://hooks.example.com/video"
        )
        |> VideoAPI.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert body["resolution"] == "1080P"
      assert body["callback_url"] == "https://hooks.example.com/video"
      refute Map.has_key?(body, "ratio")
      refute Map.has_key?(body, "duration")
    end

    test "skips media references that are not URL strings" do
      body =
        request(:video,
          content: [
            prompt: "Dance",
            first_frame_image: 42,
            reference_images: ["https://example.com/a.png", nil, :b],
            reference_audio: "https://example.com/beat.mp3"
          ]
        )
        |> VideoAPI.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert body["content"] == [
               %{"type" => "text", "text" => "Dance"},
               %{
                 "type" => "image_url",
                 "image_url" => %{"url" => "https://example.com/a.png"},
                 "role" => "reference_image"
               },
               %{
                 "type" => "audio_url",
                 "audio_url" => %{"url" => "https://example.com/beat.mp3"},
                 "role" => "reference_audio"
               }
             ]
    end

    test "sends empty content when content is not a keyword list" do
      body =
        request(:video, content: nil)
        |> VideoAPI.encode_body()
        |> ReqLLM.Test.Helpers.json_body()

      assert body["content"] == []
    end
  end

  describe "decode_response errors" do
    test "non-200 responses without a MiniMax error body are reported as HTTP errors" do
      for body <- [%{"message" => "upstream failure"}, "<html>Bad Gateway</html>"] do
        assert %ReqLLM.Error.API.Response{reason: "MiniMax Video API error", status: 502} =
                 error = decode(:video, 502, body)

        assert error.response_body == body
      end
    end

    test "base_resp failures override the HTTP status" do
      error = decode(:video, 200, %{"base_resp" => %{"status_code" => 1008}})

      assert %ReqLLM.Error.API.Response{
               reason: "MiniMax error 1008: MiniMax video generation failed"
             } =
               error

      error =
        decode(:video_query, 200, %{
          "base_resp" => %{"status_code" => 2013, "status_msg" => "invalid params"}
        })

      assert error.reason == "MiniMax error 2013: invalid params"
    end

    test "a create response without task_id is malformed" do
      body = %{"base_resp" => %{"status_code" => 0}}

      assert %ReqLLM.Error.API.Response{
               reason: "MiniMax Video API error: missing task_id in response",
               status: 200,
               response_body: ^body
             } = decode(:video, 200, body)
    end

    test "a query response without task is malformed" do
      assert %ReqLLM.Error.API.Response{
               reason: "MiniMax Video API error: missing task in response",
               status: 200
             } = decode(:video_query, 200, %{"id" => "task-1"})
    end
  end

  describe "decode_response task fields" do
    test "missing, null and unknown statuses are treated as queued" do
      for task <- [%{}, %{"status" => nil}, %{"status" => "pending"}] do
        assert %Task{task_id: "task-9", status: :queued} =
                 decode(:video_query, 200, %{"task" => Map.put(task, "id", "task-9")})
      end
    end

    test "errors without a code keep only the message, malformed errors are dropped" do
      assert %Task{status: :failed, error: "content blocked"} =
               decode(:video_query, 200, %{
                 "task" => %{
                   "id" => "t",
                   "status" => "failed",
                   "error" => %{"message" => "content blocked"}
                 }
               })

      assert %Task{status: :failed, error: nil} =
               decode(:video_query, 200, %{
                 "task" => %{"id" => "t", "status" => "failed", "error" => "boom"}
               })
    end
  end

  test "video generation does not stream" do
    assert VideoAPI.decode_stream_event(%{data: %{}}, nil) == []

    assert {:error,
            %ReqLLM.Error.Invalid.Parameter{parameter: "streaming not supported for :video"}} =
             VideoAPI.attach_stream(nil, nil, [], ReqLLM.Finch)
  end
end

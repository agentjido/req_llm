defmodule ReqLLM.Providers.Minimax.VideoAPIV1Test do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Minimax.VideoAPIV1
  alias ReqLLM.Video.Task

  defp request(operation, extra) do
    Req.new(url: VideoAPIV1.path())
    |> Req.Request.register_options([
      :model,
      :content,
      :duration,
      :resolution,
      :prompt_optimizer,
      :fast_pretreatment,
      :callback_url,
      :operation,
      :task_id,
      :file_id
    ])
    |> Req.Request.merge_options([model: "MiniMax-Hailuo-2.3", operation: operation] ++ extra)
  end

  defp decode(operation, status, body) do
    {_req, result} =
      VideoAPIV1.decode_response(
        {request(operation, task_id: "task-1"), %Req.Response{status: status, body: body}}
      )

    case result do
      %Req.Response{body: decoded} -> decoded
      error -> error
    end
  end

  test "encode_body converts atoms and drops values of the wrong type" do
    body =
      request(:video,
        content: [prompt: :sunrise, first_frame_image: 7],
        resolution: :"1080P",
        duration: 6.0,
        prompt_optimizer: "yes",
        fast_pretreatment: true
      )
      |> VideoAPIV1.encode_body()
      |> ReqLLM.Test.Helpers.json_body()

    assert body == %{
             "model" => "MiniMax-Hailuo-2.3",
             "prompt" => "sunrise",
             "resolution" => "1080P",
             "fast_pretreatment" => true
           }

    minimal =
      request(:video, content: [prompt: "Rain"], callback_url: "https://hooks.example.com/v1")
      |> VideoAPIV1.encode_body()
      |> ReqLLM.Test.Helpers.json_body()

    assert minimal == %{
             "model" => "MiniMax-Hailuo-2.3",
             "prompt" => "Rain",
             "callback_url" => "https://hooks.example.com/v1"
           }
  end

  test "a successful create response that is not JSON is malformed" do
    assert %ReqLLM.Error.API.Response{
             reason: "MiniMax Video API error: missing task_id in response",
             response_body: "accepted"
           } = decode(:video, 200, "accepted")
  end

  test "preserves non-JSON proxy errors and malformed error bodies" do
    for body <- ["<html>Bad Gateway</html>", [], nil, %{"base_resp" => "bad gateway"}] do
      assert %ReqLLM.Error.API.Response{
               reason: "MiniMax Video API error",
               status: 502,
               response_body: ^body
             } =
               decode(:video, 502, body)
    end
  end

  test "keeps the provider reason for a structured HTTP failure" do
    body = %{"base_resp" => %{"status_code" => 1004, "status_msg" => "auth failed"}}

    assert %ReqLLM.Error.API.Response{reason: "MiniMax error 1004: auth failed", status: 401} =
             decode(:video, 401, body)
  end

  test "non-2xx JSON bodies without base_resp get a generic reason" do
    assert %ReqLLM.Error.API.Response{reason: "MiniMax Video API error", status: 500} =
             decode(:video, 500, %{"message" => "internal"})
  end

  test "base_resp failures surface on retrieve and upload" do
    body = %{"base_resp" => %{"status_code" => 1004, "status_msg" => "auth failed"}}

    for operation <- [:video_retrieve, :video_upload] do
      assert %ReqLLM.Error.API.Response{reason: "MiniMax error 1004: auth failed"} =
               decode(operation, 200, body)
    end
  end

  test "a create response without task_id is malformed" do
    assert %ReqLLM.Error.API.Response{
             reason: "MiniMax Video API error: missing task_id in response",
             status: 200
           } = decode(:video, 200, %{"base_resp" => %{"status_code" => 0}})
  end

  test "a non-Fail query with a base_resp error code is an error" do
    body = %{
      "status" => "Processing",
      "base_resp" => %{"status_code" => 1027}
    }

    assert %ReqLLM.Error.API.Response{reason: "MiniMax error 1027: MiniMax video query failed"} =
             decode(:video_query, 200, body)
  end

  test "an unknown query status is treated as queued" do
    assert %Task{task_id: "task-1", status: :queued, error: nil} =
             decode(:video_query, 200, %{"status" => "Waiting"})
  end

  test "video generation does not stream" do
    assert VideoAPIV1.decode_stream_event(%{data: %{}}, nil) == []

    assert {:error,
            %ReqLLM.Error.Invalid.Parameter{parameter: "streaming not supported for :video"}} =
             VideoAPIV1.attach_stream(nil, nil, [], ReqLLM.Finch)
  end
end

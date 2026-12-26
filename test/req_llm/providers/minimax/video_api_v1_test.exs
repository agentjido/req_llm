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

  test "preserves non-JSON proxy errors and malformed error bodies" do
    for {status, body} <- [
          {502, "<html>Bad Gateway</html>"},
          {502, []},
          {502, nil},
          {502, %{"base_resp" => "bad gateway"}},
          {500, %{"message" => "internal"}}
        ] do
      result = decode(:video, status, body)

      assert match?(
               %ReqLLM.Error.API.Response{
                 reason: "MiniMax Video API error",
                 status: ^status,
                 response_body: ^body
               },
               result
             ),
             "status #{status}, body #{inspect(body)}: got #{inspect(result)}"
    end
  end

  test "keeps the provider reason for a structured HTTP failure" do
    body = %{"base_resp" => %{"status_code" => 1004, "status_msg" => "auth failed"}}

    assert %ReqLLM.Error.API.Response{reason: "MiniMax error 1004: auth failed", status: 401} =
             decode(:video, 401, body)
  end

  test "base_resp failures surface on retrieve and upload" do
    body = %{"base_resp" => %{"status_code" => 1004, "status_msg" => "auth failed"}}

    for operation <- [:video_retrieve, :video_upload] do
      assert %ReqLLM.Error.API.Response{reason: "MiniMax error 1004: auth failed"} =
               decode(operation, 200, body)
    end
  end

  test "a create response without task_id is malformed" do
    for body <- ["accepted", %{"base_resp" => %{"status_code" => 0}}] do
      result = decode(:video, 200, body)

      assert match?(
               %ReqLLM.Error.API.Response{
                 reason: "MiniMax Video API error: missing task_id in response",
                 status: 200,
                 response_body: ^body
               },
               result
             ),
             "body #{inspect(body)}: got #{inspect(result)}"
    end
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

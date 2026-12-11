defmodule ReqLLM.VideoPlanningTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Video.Task

  @unknown "nonexistent_provider:no-such-model"

  defp minimax_video_model do
    %LLMDB.Model{
      id: "MiniMax-H3",
      model: "MiniMax-H3",
      provider_model_id: "MiniMax-H3",
      provider: :minimax,
      name: "MiniMax-H3",
      family: "minimax-h3",
      capabilities: %{video: true},
      limits: %{},
      extra: %{}
    }
  end

  test "query_video returns the task shape through the planning input" do
    HTTPTest.stub(__MODULE__, fn _req ->
      HTTPTest.json(%{
        "task" => %{
          "id" => "task-1",
          "model" => "MiniMax-H3",
          "status" => "succeeded",
          "content" => %{"url" => "https://cdn.example.com/output.mp4"}
        }
      })
    end)

    assert {:ok, %Task{status: :succeeded, url: "https://cdn.example.com/output.mp4"}} =
             ReqLLM.Video.query_video(minimax_video_model(), "task-1",
               api_key: "test-key",
               http_options: [adapter: {HTTPTest, __MODULE__}]
             )
  end

  test "every video operation returns the model resolution error for an unknown model" do
    {:error, expected} = ReqLLM.model(@unknown)

    assert {:error, ^expected} = ReqLLM.Video.generate_video(@unknown, prompt: "A cat")
    assert {:error, ^expected} = ReqLLM.Video.query_video(@unknown, "task-1")
    assert {:error, ^expected} = ReqLLM.Video.wait_video(@unknown, "task-1")
    assert {:error, ^expected} = ReqLLM.Video.retrieve_file(@unknown, "file-1")
    assert {:error, ^expected} = ReqLLM.Video.upload_file(@unknown, "bytes")
  end
end

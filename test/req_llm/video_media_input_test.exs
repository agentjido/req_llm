defmodule ReqLLM.VideoMediaInputTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Minimax, async: true

  alias ReqLLM.Video

  defp video_model(id, family) do
    %LLMDB.Model{
      id: id,
      model: id,
      provider_model_id: id,
      provider: :minimax,
      name: id,
      family: family,
      capabilities: %{video: true},
      limits: %{},
      extra: %{}
    }
  end

  defp h3_model, do: video_model("MiniMax-H3", "minimax-h3")
  defp hailuo_model, do: video_model("MiniMax-Hailuo-2.3", "minimax-hailuo")

  defp chat_model do
    %{video_model("MiniMax-M2.7", "minimax-m2") | capabilities: %{chat: true}}
  end

  defp stub_v1_create(test_pid) do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:v1_body, Jason.decode!(body)})

      Req.Test.json(conn, %{"task_id" => "task-v1", "base_resp" => %{"status_code" => 0}})
    end)
  end

  defp request_opts do
    [api_key: "test-key", req_http_options: [plug: {Req.Test, __MODULE__}]]
  end

  describe "default options and model validation" do
    test "every operation rejects a model without video support before any request" do
      model = chat_model()

      for result <- [
            Video.query_video(model, "task-1"),
            Video.wait_video(model, "task-1"),
            Video.retrieve_file(model, "file-1"),
            Video.upload_file(model, "bytes"),
            Video.validate_model(model)
          ] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} = result
        assert parameter =~ "does not appear to support video generation"
      end
    end

    test "validate_model/1 returns the resolved model for a video-capable model" do
      assert {:ok, %LLMDB.Model{id: "MiniMax-H3"}} = Video.validate_model(h3_model())
    end

    test "supported_models/0 lists catalog specs that validate as video models" do
      specs = Video.supported_models()

      assert "minimax:MiniMax-H3" in specs
      assert specs == Enum.uniq(specs)

      for spec <- specs do
        assert {:ok, %LLMDB.Model{}} = Video.validate_model(spec)
      end
    end
  end

  describe "input validation" do
    test "rejects content that is not a keyword list" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               Video.generate_video(h3_model(), "A cat")

      assert parameter == "video content must be a keyword list with a :prompt"
    end

    test "rejects an upload that is not a binary" do
      assert {:error,
              %ReqLLM.Error.Invalid.Parameter{parameter: "uploaded file must be a binary"}} =
               Video.upload_file(h3_model(), :not_binary, api_key: "test-key")
    end

    test "rejects invalid wait options" do
      assert {:error, %NimbleOptions.ValidationError{key: :poll_interval}} =
               Video.wait_video(h3_model(), "task-1", poll_interval: -1)
    end

    test "stops at the first invalid entry in a list of media values" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Video.generate_video(
                 h3_model(),
                 [
                   prompt: "A cat",
                   reference_images: ["https://x/a.png", {:upload, nil, "image/png"}]
                 ],
                 request_opts()
               )
    end

    @tag :tmp_dir
    test "returns the file read error for a missing media path", %{tmp_dir: tmp_dir} do
      assert {:error, :enoent} =
               Video.generate_video(
                 hailuo_model(),
                 [prompt: "A cat", first_frame_image: {:file, Path.join(tmp_dir, "missing.png")}],
                 request_opts()
               )
    end
  end

  describe "V1 inline media" do
    @tag :tmp_dir
    test "inlines file media as data URLs typed from the file extension", %{tmp_dir: tmp_dir} do
      expected = %{
        "a.JPG" => "image/jpeg",
        "b.jpeg" => "image/jpeg",
        "c.webp" => "image/webp",
        "d.heic" => "image/heic",
        "e.heif" => "image/heif",
        "f.mp4" => "video/mp4",
        "g.mov" => "video/quicktime",
        "h.wav" => "audio/wav",
        "i.mp3" => "audio/mpeg",
        "j.bin" => "application/octet-stream"
      }

      stub_v1_create(self())

      for {name, media_type} <- expected do
        path = Path.join(tmp_dir, name)
        File.write!(path, "bytes")

        assert {:ok, %Video.Task{task_id: "task-v1"}} =
                 Video.generate_video(
                   hailuo_model(),
                   [prompt: "A cat", first_frame_image: {:file, path}],
                   request_opts()
                 )

        assert_receive {:v1_body, body}
        assert body["first_frame_image"] == "data:#{media_type};base64,#{Base.encode64("bytes")}"
      end
    end
  end

  describe "wait_video/3 errors" do
    test "returns a non-transient query error without retrying" do
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        :counters.add(counter, 1, 1)

        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"base_resp" => %{"status_code" => 2013, "status_msg" => "bad task"}})
      end)

      assert {:error, %ReqLLM.Error.API.Request{status: 2013, reason: reason}} =
               Video.wait_video(
                 h3_model(),
                 "task-1",
                 [poll_interval: 1, max_transient_retries: 3] ++ request_opts()
               )

      assert reason =~ "bad task"
      assert :counters.get(counter, 1) == 1
    end
  end
end

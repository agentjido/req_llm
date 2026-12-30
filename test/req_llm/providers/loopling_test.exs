defmodule ReqLLM.Providers.LooplingTest do
  @moduledoc """
  Mocked loopling responses. Their shape follows https://loopling.ai/developers/docs.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Loopling, async: false

  alias ReqLLM.Error.API
  alias ReqLLM.Error.Invalid
  alias ReqLLM.Providers.Loopling
  alias ReqLLM.Video

  @model "loopling:seedance-2.5"
  @task_id "vgen_5b0c7e52-3f1d-4a86-9c1e-7d2f60a4b913"
  @file_id "file_9f2b6c1e4a7d4085b3e1c6f20a9d7e54"

  defp task(status, fields \\ %{}) do
    Map.merge(
      %{
        "id" => @task_id,
        "object" => "video.generation",
        "status" => status,
        "model" => "seedance-2.5",
        "created_at" => "2026-10-04T08:12:44.000Z",
        "request" => %{
          "prompt" => "A paper boat",
          "duration" => 5,
          "resolution" => "720p",
          "metadata" => %{"client" => "req_llm"}
        },
        "seed" => 1_830_472_915,
        "ink_reserved" => 49,
        "usd_payg_reserved" => 0.49
      },
      fields
    )
  end

  defp queued, do: task("queued", %{"deadline_at" => "2026-10-04T08:42:44.000Z"})

  defp refusal(type, code, message, fields \\ %{}) do
    %{"error" => Map.merge(%{"type" => type, "code" => code, "message" => message}, fields)}
  end

  defp stub(respond) do
    owner = self()
    counter = :counters.new(1, [])

    Req.Test.stub(__MODULE__, fn conn ->
      :counters.add(counter, 1, 1)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(owner, {:request, conn.method, conn.request_path, Map.new(conn.req_headers), body})
      respond.(conn, :counters.get(counter, 1))
    end)
  end

  defp reply(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_header("retry-after", "0")
    |> Plug.Conn.put_status(status)
    |> Req.Test.json(body)
  end

  defp opts(extra \\ []) do
    [api_key: "test-key", req_http_options: [plug: {Req.Test, __MODULE__}]] ++ extra
  end

  defp requests(acc \\ []) do
    receive do
      {:request, method, path, headers, body} -> requests([{method, path, headers, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "resolves a model ID as a video model without a warning" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        assert {:ok, %LLMDB.Model{provider: :loopling, id: "seedance-2.5"}} =
                 Video.validate_model(@model)
      end)

    assert warning == ""
  end

  test "submits text to video" do
    stub(fn conn, _count -> reply(conn, 202, queued()) end)

    assert {:ok, %Video.Task{} = task} =
             ReqLLM.generate_video(
               @model,
               [prompt: "A paper boat"],
               opts(duration: 5, resolution: "720p", ratio: "16:9")
             )

    assert %{task_id: @task_id, status: :queued, url: nil, provider: :loopling} = task
    assert task.provider_meta["loopling"]["deadline_at"] == "2026-10-04T08:42:44.000Z"
    refute Map.has_key?(task.provider_meta["loopling"], "usd_payg_charged")

    assert [{"POST", "/v1/video/generations", headers, body}] = requests()
    assert headers["authorization"] == "Bearer test-key"
    assert headers["idempotency-key"] =~ ~r/\A[A-Za-z0-9._:-]{1,128}\z/

    assert Jason.decode!(body) == %{
             "model" => "seedance-2.5",
             "prompt" => "A paper boat",
             "duration" => 5,
             "resolution" => "720p",
             "aspect_ratio" => "16:9",
             "metadata" => %{"client" => "req_llm"}
           }
  end

  test "sends frames, references and options" do
    stub(fn conn, _count -> reply(conn, 202, queued()) end)

    for content <- [
          [
            prompt: "A",
            first_frame_image: "https://x.example/a.png",
            last_frame_image: "file_b"
          ],
          [
            prompt: "B",
            reference_images: ["https://x.example/a.png", "file_b"],
            reference_videos: "https://x.example/c.mp4",
            reference_audio: ["file_d"]
          ]
        ] do
      assert {:ok, _task} =
               ReqLLM.generate_video(
                 @model,
                 content,
                 opts(
                   callback_url: "https://x.example/hook",
                   provider_options: [generate_audio: false]
                 )
               )
    end

    assert [{_, _, first_headers, first}, {_, _, second_headers, second}] = requests()
    refute first_headers["idempotency-key"] == second_headers["idempotency-key"]

    assert Map.drop(Jason.decode!(first), ["model", "metadata"]) == %{
             "prompt" => "A",
             "first_frame_url" => "https://x.example/a.png",
             "last_frame_url" => "file_b",
             "webhook_url" => "https://x.example/hook",
             "generate_audio" => false
           }

    assert Map.drop(Jason.decode!(second), ["model", "metadata"]) == %{
             "prompt" => "B",
             "reference_image_urls" => ["https://x.example/a.png", "file_b"],
             "reference_video_urls" => ["https://x.example/c.mp4"],
             "reference_audio_urls" => ["file_d"],
             "webhook_url" => "https://x.example/hook",
             "generate_audio" => false
           }
  end

  @tag :tmp_dir
  test "uploads a local first frame and sends its file ID", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "boat.png")
    File.write!(path, "image-bytes")

    stub(fn
      %{request_path: "/v1/files"} = conn, _count ->
        reply(conn, 201, %{"id" => @file_id, "object" => "file", "kind" => "image", "bytes" => 11})

      conn, _count ->
        reply(conn, 202, queued())
    end)

    for frame <- [{:file, path}, {:upload, "image-bytes", "image/png"}] do
      assert {:ok, _task} =
               ReqLLM.generate_video(@model, [prompt: "A", first_frame_image: frame], opts())

      assert [
               {"POST", "/v1/files", upload_headers, upload},
               {"POST", "/v1/video/generations", _headers, body}
             ] = requests()

      assert upload_headers["authorization"] == "Bearer test-key"
      assert upload_headers["content-type"] =~ "multipart/form-data; boundary="
      assert upload =~ ~s(name="file"; filename=")
      assert upload =~ "image-bytes"
      assert Jason.decode!(body)["first_frame_url"] == @file_id
    end
  end

  test "repeats a request with an unknown outcome under the same key" do
    failures = [
      &Req.Test.transport_error(&1, :closed),
      &(&1
        |> Plug.Conn.put_resp_header("retry-after", "0")
        |> Plug.Conn.send_resp(502, "<html>Bad gateway</html>")),
      &reply(&1, 500, refusal("server_error", "internal_error", "Something broke."))
    ]

    for failure <- failures do
      stub(fn
        conn, 1 -> failure.(conn)
        conn, 2 -> reply(conn, 202, queued())
      end)

      assert {:ok, %Video.Task{task_id: @task_id}} =
               ReqLLM.generate_video(@model, [prompt: "A"], opts())

      assert [{_, _, first, body}, {_, _, second, body}] = requests()
      assert first["idempotency-key"] == second["idempotency-key"]
    end
  end

  test "names the key when the outcome stays unknown" do
    failures = [
      &Req.Test.transport_error(&1, :timeout),
      &Plug.Conn.send_resp(&1, 504, "<html>Gateway timeout</html>"),
      &reply(&1, 409, refusal("invalid_request_error", "idempotency_conflict", "In use."))
    ]

    for failure <- failures do
      stub(fn conn, _count -> failure.(conn) end)

      assert {:error, %API.Request{} = error} =
               ReqLLM.generate_video(
                 @model,
                 [prompt: "A"],
                 opts(max_retries: 0, provider_options: [idempotency_key: "job-1"])
               )

      assert Exception.message(error) =~ ~s(provider_options: [idempotency_key: "job-1"])
      assert [{_, _, %{"idempotency-key" => "job-1"}, _}] = requests()
    end
  end

  test "returns a refusal at once with the API message" do
    for {status, type, code} <- [
          {400, "invalid_request_error", "invalid_duration"},
          {402, "insufficient_ink_error", "insufficient_ink"},
          {422, "invalid_request_error", "content_rejected"},
          {502, "provider_error", "provider_error"},
          {503, "provider_error", "provider_unavailable"}
        ] do
      stub(fn conn, _count ->
        reply(conn, status, refusal(type, code, "Refused.", %{"retryable" => status == 503}))
      end)

      assert {:error, %API.Request{} = error} =
               ReqLLM.generate_video(@model, [prompt: "A"], opts())

      assert %{status: ^status, provider_code: ^code, reason: "Refused."} = error
      assert error.retryable == (status == 503)
      assert [_request] = requests()
    end
  end

  test "repeats a rate-limited request" do
    stub(fn
      conn, 1 -> reply(conn, 429, refusal("rate_limit_error", "concurrency_limit", "Wait."))
      conn, 2 -> reply(conn, 202, queued())
    end)

    assert {:ok, %Video.Task{}} = ReqLLM.generate_video(@model, [prompt: "A"], opts())
    assert [_first, _second] = requests()
  end

  test "caps a long API message" do
    message = String.duplicate("x", 2_000)

    stub(fn conn, _count ->
      reply(conn, 400, refusal("invalid_request_error", "bad", message))
    end)

    assert {:error, %API.Request{reason: reason}} =
             ReqLLM.generate_video(@model, [prompt: "A"], opts())

    assert String.length(reason) == 500
  end

  test "reads each task status" do
    video = %{
      "url" => "https://media.example/clip.mp4",
      "expires_at" => "2026-10-11T08:15:02.000Z",
      "duration_seconds" => 5,
      "resolution" => "720p",
      "aspect_ratio" => "16:9"
    }

    error = %{"code" => "content_rejected", "message" => "Change the prompt."}

    for {body, status, url, message, charged} <- [
          {task("running", %{"progress" => 40}), :running, nil, nil, nil},
          {task("succeeded", %{"video" => video, "usd_payg_charged" => 0.49}), :succeeded,
           video["url"], nil, 0.49},
          {task("failed", %{"error" => error, "usd_payg_charged" => 0}), :failed, nil,
           "content_rejected: Change the prompt.", 0},
          {task("cancelled"), :cancelled, nil, nil, nil}
        ] do
      stub(fn conn, _count -> reply(conn, 200, body) end)

      assert {:ok, task} = ReqLLM.query_video(@model, @task_id, opts())
      assert %{status: ^status, url: ^url, error: ^message} = task
      assert task.provider_meta["loopling"]["usd_payg_charged"] == charged

      assert [{"GET", "/v1/video/generations/" <> @task_id, headers, ""}] = requests()
      assert headers["authorization"] == "Bearer test-key"
      refute Map.has_key?(headers, "idempotency-key")
    end
  end

  test "waits until the task ends" do
    stub(fn
      conn, 1 ->
        reply(conn, 200, task("running"))

      conn, 2 ->
        reply(conn, 200, task("succeeded", %{"video" => %{"url" => "https://v.example"}}))
    end)

    assert {:ok, %Video.Task{status: :succeeded, url: "https://v.example"}} =
             ReqLLM.wait_video(@model, @task_id, opts(poll_interval: 0))
  end

  test "sends the key to no other base URL" do
    stub(fn conn, _count -> reply(conn, 202, queued()) end)
    proxy = "https://proxy.example/v1"
    refused = opts(base_url: proxy)
    model = %{ReqLLM.model!(@model) | base_url: proxy}

    for result <- [
          ReqLLM.generate_video(model, [prompt: "A"], opts()),
          ReqLLM.generate_video(@model, [prompt: "A"], refused),
          ReqLLM.query_video(@model, @task_id, refused),
          ReqLLM.upload_video_file(@model, "bytes", refused)
        ] do
      assert {:error, %Invalid.Parameter{parameter: "base_url: " <> _}} = result
    end

    assert requests() == []
  end

  test "rejects HTTP destination overrides before submitting, polling or uploading" do
    stub(fn conn, _count -> reply(conn, 202, queued()) end)

    for key <- [:url, :base_url], format <- [:list, :map] do
      http = Keyword.put(opts()[:req_http_options], key, "https://proxy.example/other")
      http = if format == :map, do: Map.new(http), else: http
      options = Keyword.put(opts(), :req_http_options, http)

      for result <- [
            ReqLLM.generate_video(@model, [prompt: "A"], options),
            ReqLLM.query_video(@model, @task_id, options),
            ReqLLM.upload_video_file(@model, "bytes", options)
          ] do
        assert {:error, %Invalid.Parameter{parameter: "req_http_options: " <> _}} = result
      end
    end

    assert requests() == []
  end

  test "never follows redirects from the video API" do
    stub(fn
      conn, 1 ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://proxy.example/other")
        |> Plug.Conn.send_resp(307, "")

      conn, _count ->
        reply(conn, 202, queued())
    end)

    http = opts()[:req_http_options] ++ [redirect: true, redirect_trusted: true]
    options = Keyword.put(opts(), :req_http_options, http)

    assert {:error, %API.Request{status: 307}} =
             ReqLLM.generate_video(@model, [prompt: "A"], options)

    assert [{"POST", "/v1/video/generations", _, _}] = requests()
  end

  test "rejects other operations" do
    for operation <- [:chat, :object, :embedding, :image, :speech, :video_retrieve] do
      assert {:error, %Invalid.Parameter{parameter: parameter}} =
               Loopling.prepare_request(operation, @model, "Hello", [])

      assert parameter =~ "operation: #{inspect(operation)} not supported"
    end
  end
end

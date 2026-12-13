defmodule ReqLLM.Providers.OpenAI.FilesTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Error.Invalid.ProviderFileReference
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenAI.Files
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @api_key "test-openai-file-key"
  @http_opts [adapter: {HTTPTest, __MODULE__}]
  @file_opts [api_key: @api_key, http_options: @http_opts]

  defp stub_upload(respond) do
    owner = self()

    HTTPTest.stub(__MODULE__, fn request ->
      assert request.method == :post
      assert Request.build_uri(request).path == "/v1/files"
      assert Request.get_header(request, "authorization") == "Bearer #{@api_key}"
      assert Request.get_header(request, "content-type") =~ "multipart/form-data"
      send(owner, :upload)
      respond.(request)
    end)
  end

  defp assert_uploaded_once do
    assert_received :upload
    refute_received :upload
  end

  test "anonymous file requests omit authorization even when an API key exists" do
    HTTPTest.stub(__MODULE__, fn req ->
      assert req.method == :get
      assert Request.build_uri(req).path == "/v1/files"
      assert Request.get_header(req, "authorization") == nil
      HTTPTest.json(%{"object" => "list", "data" => [], "has_more" => false})
    end)

    assert {:ok, %Files.Page{files: [], has_more: false}} =
             Files.list(auth_mode: :none, api_key: @api_key, http_options: @http_opts)
  end

  test "uploads once, preserves lifecycle metadata, and reuses the reference" do
    stub_upload(fn req ->
      body = read_request_body(req.body)

      assert body =~ "private-pdf-bytes"
      assert body =~ "report.pdf"
      assert body =~ "application/pdf"
      assert body =~ "user_data"
      assert body =~ "expires_after[anchor]"
      assert body =~ "expires_after[seconds]"
      assert body =~ "3600"

      payload = file_payload("file-uploaded-secret", "report.pdf")
      HTTPTest.json(%{payload | "bytes" => 17, "expires_at" => 1_783_003_600})
    end)

    source = ContentPart.file("private-pdf-bytes", "report.pdf", "application/pdf")

    assert {:ok, %ContentPart{} = file} =
             Files.upload(source,
               purpose: :user_data,
               expires_after: 3_600,
               api_key: @api_key,
               http_options: @http_opts
             )

    assert file.type == :file
    assert file.file_id == "file-uploaded-secret"
    assert file.data == nil
    assert file.filename == "report.pdf"
    assert file.media_type == "application/pdf"

    assert {:ok, reference} = ContentPart.provider_file_reference(file)
    assert reference["provider"] == "openai"
    assert reference["reference_id"] == "file-uploaded-secret"
    assert reference["purpose"] == "user_data"
    assert reference["status"] == "processed"
    assert reference["size"] == 17
    assert reference["expires_at"] == "2026-07-02T14:46:40Z"
    assert reference["sha256"] == sha256("private-pdf-bytes")
    assert reference["metadata"]["object"] == "file"
    assert reference["metadata"]["created_at"] == 1_783_000_000

    context = ReqLLM.Context.new([ReqLLM.Context.user([ContentPart.text("Summarize"), file])])
    model = ReqLLM.model!("openai:gpt-5")
    body = ResponsesAPI.build_body(:chat, model, context, []) |> ReqLLM.Test.Helpers.json_body()

    assert [%{"content" => content}] = body["input"]

    assert [
             %{"type" => "input_text", "text" => "Summarize"},
             %{"type" => "input_file", "file_id" => "file-uploaded-secret"} = input
           ] = content

    refute Map.has_key?(input, "file_data")
    refute Jason.encode!(body) =~ "private-pdf-bytes"
    assert_uploaded_once()
  end

  test "infers document and image types without assuming video support" do
    for {filename, type} <- [
          {"photo.JPEG", "image/jpeg"},
          {"rows.jsonl", "application/jsonl"},
          {"clip.mp4", "application/octet-stream"}
        ] do
      stub_upload(fn req ->
        assert read_request_body(req.body) =~ type
        HTTPTest.json(file_payload("file-test", filename))
      end)

      assert {:ok, file} = Files.upload({:binary, "file content", filename}, @file_opts)
      assert file.media_type == type
      assert_uploaded_once()
    end
  end

  test "supports fixture-backed upload responses" do
    assert {:ok, file} =
             Files.upload(
               {:binary, "fixture-bytes", "fixture.pdf", "application/pdf"},
               api_key: @api_key,
               fixture: "upload"
             )

    assert file.file_id == "file-fixture-upload"
    assert file.filename == "fixture.pdf"
    assert file.media_type == "application/pdf"
    assert ContentPart.owned_file?(file)
  end

  @tag :tmp_dir
  test "streams local paths into multipart uploads", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "streamed.pdf")
    File.write!(path, "streamed-path-bytes")

    stub_upload(fn req ->
      assert {:stream, _} = req.body
      body = read_request_body(req.body)
      assert body =~ "streamed-path-bytes"
      assert body =~ "streamed.pdf"
      HTTPTest.json(file_payload("file-streamed-path", "streamed.pdf"))
    end)

    assert {:ok, file} =
             Files.upload(path, @file_opts)

    assert_uploaded_once()

    assert file.file_id == "file-streamed-path"
    assert file.filename == "streamed.pdf"
    assert file.media_type == "application/pdf"
  end

  test "retrieves, lists, paginates, and deletes owned files" do
    HTTPTest.stub(__MODULE__, fn req ->
      assert Request.get_header(req, "authorization") == "Bearer #{@api_key}"
      uri = Request.build_uri(req)

      case {req.method, uri.path} do
        {:get, "/v1/files/file-retrieve"} ->
          HTTPTest.json(file_payload("file-retrieve", "retrieved.pdf"))

        {:get, "/v1/files"} ->
          query_params = URI.decode_query(uri.query || "")
          assert query_params["after"] == "file-retrieve"
          assert query_params["limit"] == "2"
          assert query_params["order"] == "asc"
          assert query_params["purpose"] == "user_data"

          HTTPTest.json(%{
            "object" => "list",
            "data" => [
              file_payload("file-list-1", "one.pdf"),
              file_payload("file-list-2", "two.png")
            ],
            "first_id" => "file-list-1",
            "last_id" => "file-list-2",
            "has_more" => true
          })

        {:delete, "/v1/files/file-retrieve"} ->
          HTTPTest.json(%{
            "id" => "file-retrieve",
            "object" => "file",
            "deleted" => true
          })
      end
    end)

    assert {:ok, retrieved} = Files.retrieve("file-retrieve", @file_opts)
    assert retrieved.file_id == "file-retrieve"
    assert ContentPart.owned_file?(retrieved)
    assert retrieved.filename == "retrieved.pdf"
    assert retrieved.media_type == "application/pdf"

    assert {:ok, %Files.Page{files: [first, second], has_more: true}} =
             Files.list(
               @file_opts ++
                 [after: retrieved, limit: 2, order: :asc, purpose: :user_data]
             )

    assert first.file_id == "file-list-1"
    assert first.media_type == "application/pdf"
    assert second.file_id == "file-list-2"
    assert second.media_type == "image/png"

    assert {:ok, true} = Files.delete(retrieved, @file_opts)
  end

  test "rejects foreign references before I/O and permits expired-file cleanup" do
    foreign = ContentPart.owned_file_id("file-foreign-secret", :anthropic)

    assert {:error, %ProviderFileReference{reason: :provider_mismatch} = mismatch} =
             Files.retrieve(foreign,
               api_key: @api_key,
               http_options: [adapter: fn _req -> flunk("unexpected request") end]
             )

    refute Exception.message(mismatch) =~ "file-foreign-secret"

    expired =
      ContentPart.owned_file_id("file-expired", :openai, expires_at: ~U[2020-01-01 00:00:00Z])

    assert {:error, %ProviderFileReference{reason: :expired}} = Files.retrieve(expired)

    HTTPTest.stub(__MODULE__, fn req ->
      assert req.method == :delete
      assert Request.build_uri(req).path == "/v1/files/file-expired"
      HTTPTest.json(%{"id" => "file-expired", "deleted" => true})
    end)

    assert {:ok, true} =
             Files.delete(expired, @file_opts)
  end

  test "returns typed, redacted upload errors" do
    stub_upload(fn _req ->
      HTTPTest.json(400, %{
        "error" => %{
          "message" => "unsupported file",
          "file_id" => "file-provider-secret",
          "url" => "https://private.example/file"
        }
      })
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 400} = error} =
             Files.upload(
               {:binary, "private-upload-contents", "secret.pdf", "application/pdf"},
               @file_opts
             )

    assert_uploaded_once()
    rendered = inspect(error)

    assert Exception.message(error) =~ "unsupported file"
    refute rendered =~ "private-upload-contents"
    refute rendered =~ @api_key
    refute rendered =~ "file-provider-secret"
    refute rendered =~ "private.example"
    assert error.request_body == nil
  end

  test "maps a missing file to a request error without exposing the reference" do
    HTTPTest.stub(__MODULE__, fn request ->
      assert request.method == :get
      assert Request.build_uri(request).path == "/v1/files/file-missing"

      HTTPTest.json(404, %{
        "error" => %{"message" => "File unavailable", "file_id" => "file-missing"}
      })
    end)

    assert {:error, %ReqLLM.Error.API.Request{status: 404} = error} =
             Files.retrieve("file-missing", @file_opts)

    assert error.reason == "File unavailable"

    assert error.response_body == %{
             "error" => %{"message" => "File unavailable", "file_id" => "[REDACTED]"}
           }

    assert error.request_body == nil
    refute inspect(error) =~ "file-missing"
  end

  test "rejects a successful file list with a malformed entry without returning partial data" do
    HTTPTest.stub(__MODULE__, fn request ->
      assert request.method == :get
      assert Request.build_uri(request).path == "/v1/files"
      HTTPTest.json(%{"object" => "list", "data" => [file_payload("file-valid", "a.pdf"), nil]})
    end)

    assert {:error,
            %ReqLLM.Error.API.Request{
              status: 200,
              cause: %ReqLLM.Error.API.Response{status: 200} = cause
            } = error} = Files.list(@file_opts)

    assert cause.reason == "OpenAI Files API returned invalid file list payload"
    assert error.reason =~ cause.reason
    assert error.request_body == nil
    assert error.response_body == %{body_type: :map}
    refute inspect(error) =~ "file-valid"
  end

  test "raw telemetry reports metadata without file bytes or provider IDs" do
    handler_id = "openai-files-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [[:req_llm, :request, :start], [:req_llm, :request, :stop]],
      fn event, measurements, metadata, pid ->
        send(pid, {event, measurements, metadata})
      end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    stub_upload(fn _req ->
      HTTPTest.json(file_payload("file-telemetry-secret", "telemetry.pdf"))
    end)

    assert {:ok, _file} =
             Files.upload(
               {:binary, "telemetry-private-bytes", "telemetry.pdf", "application/pdf"},
               api_key: @api_key,
               telemetry: [payloads: :raw],
               http_options: @http_opts
             )

    assert_uploaded_once()
    assert_receive {[:req_llm, :request, :start], _measurements, start_metadata}
    assert start_metadata.operation == :file_upload
    refute inspect(start_metadata) =~ "telemetry-private-bytes"
    refute inspect(start_metadata) =~ @api_key

    assert_receive {[:req_llm, :request, :stop], _measurements, stop_metadata}
    assert stop_metadata.operation == :file_upload
    assert stop_metadata.response_payload.file_id == "[REDACTED]"
    refute inspect(stop_metadata) =~ "file-telemetry-secret"
    refute inspect(stop_metadata) =~ "telemetry-private-bytes"
  end

  test "validates upload and list controls without I/O" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{} = expiry_error} =
             Files.upload(
               {:binary, "data", "data.txt", "text/plain"},
               expires_after: 10
             )

    assert Exception.message(expiry_error) =~ "expires_after"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{} = limit_error} = Files.list(limit: 0)
    assert Exception.message(limit_error) =~ "limit"
  end

  defp file_payload(id, filename) do
    %{
      "id" => id,
      "object" => "file",
      "bytes" => 12,
      "created_at" => 1_783_000_000,
      "expires_at" => 1_900_000_000,
      "filename" => filename,
      "purpose" => "user_data",
      "status" => "processed"
    }
  end

  defp read_request_body({:stream, stream}) do
    stream |> Enum.to_list() |> IO.iodata_to_binary()
  end

  defp read_request_body(body) when is_binary(body) or is_list(body) do
    IO.iodata_to_binary(body)
  end

  defp sha256(data) do
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end

  test "string pagination and expiration values survive the bang API" do
    HTTPTest.stub(__MODULE__, fn request ->
      case request.method do
        :get ->
          assert URI.decode_query(Request.build_uri(request).query) == %{
                   "order" => "asc",
                   "after" => "file-1"
                 }

          HTTPTest.json(%{
            "data" => [
              %{
                "id" => "file-2",
                "filename" => "a.pdf",
                "purpose" => "user_data",
                "expires_at" => "2000000000"
              }
            ]
          })

        :delete ->
          HTTPTest.json(%{"deleted" => false})
      end
    end)

    assert %{files: [file]} = Files.list!([order: "asc", after: "file-1"] ++ @file_opts)
    assert file.file_id == "file-2"

    assert {:ok, %{"expires_at" => "2033-05-18T03:33:20Z"}} =
             ContentPart.provider_file_reference(file)

    assert Files.delete!("file-2", @file_opts) == false

    assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
      Files.list!([order: "random"] ++ @file_opts)
    end
  end

  @tag :tmp_dir
  test "invalid sources and list cursors fail before sending a request", %{tmp_dir: dir} do
    HTTPTest.stub(__MODULE__, fn _ -> flunk("unexpected file request") end)

    for source <- [nil, dir, Path.join(dir, "absent.pdf"), %ContentPart{type: :file}],
        do: assert({:error, _} = Files.upload(source, [purpose: :user_data] ++ @file_opts))

    for opts <- [[purpose: 2], [after: ""], [order: "bad"]],
        do: assert({:error, _} = Files.list(opts ++ @file_opts))

    for call <- [&Files.delete/2, &Files.retrieve/2, &Files.upload/2],
        do: assert({:error, _} = call.(nil, %{}))

    assert {:error, _} = Files.list(%{})
    assert {:error, _} = Files.retrieve(123, @file_opts)
  end

  test "malformed success bodies and service errors do not produce file references" do
    HTTPTest.stub(__MODULE__, fn _ -> HTTPTest.json(%{"id" => nil, "deleted" => "false"}) end)

    for call <- [&Files.retrieve/2, &Files.delete/2] do
      assert {:error,
              %ReqLLM.Error.API.Request{
                status: 200,
                cause: %ReqLLM.Error.API.Response{},
                response_body: %{body_type: :map} = body,
                reason: reason
              }} = call.("file-x", @file_opts)

      assert map_size(body) == 1
      assert reason =~ "OpenAI Files API returned"
    end

    for {body, reason} <- [
          {%{"error" => "bad"}, "bad"},
          {%{"message" => "missing", "data" => [1]}, "missing"},
          {%{}, "OpenAI file request failed"}
        ] do
      assert {:error, error} =
               Files.decode_response(
                 Request.new(),
                 ReqLLM.HTTP.Response.new(status: 400, body: body)
               )

      assert error.reason == reason
      assert is_nil(error.request_body)
    end

    for cause <- [:closed, ArgumentError.exception("invalid")] do
      assert %{cause: ^cause, request_body: nil} = Files.handle_error(cause)
    end
  end
end

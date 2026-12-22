defmodule ReqLLM.Providers.OpenAI.FilesTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Error.Invalid.ProviderFileReference
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenAI.Files
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @api_key "test-openai-file-key"
  @http_opts [plug: {Req.Test, __MODULE__}]

  test "anonymous file requests omit authorization even when an API key exists" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/v1/files"
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      Req.Test.json(conn, %{"object" => "list", "data" => [], "has_more" => false})
    end)

    assert {:ok, %Files.Page{files: [], has_more: false}} =
             Files.list(auth_mode: :none, api_key: @api_key, req_http_options: @http_opts)
  end

  test "anonymous speech and Files reject authenticated Req defaults" do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    model = %LLMDB.Model{provider: :openai, id: "anonymous-tts-model"}

    Req.Test.stub(__MODULE__, fn _conn ->
      flunk("Anonymous requests must reject inherited credentials before HTTP dispatch")
    end)

    opts = [
      auth_mode: :none,
      api_key: "synthetic-configured-api-key",
      base_url: "http://example.invalid/v1",
      req_http_options: @http_opts
    ]

    for http_auth <- [
          [auth: {:bearer, "synthetic-inherited-credential"}],
          [headers: [{"Authorization", "Bearer synthetic-inherited-credential"}]]
        ] do
      Req.default_options(Keyword.merge(defaults, http_auth))

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/Anonymous authentication/, fn ->
        ReqLLM.speak(model, "Hello", opts)
      end

      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/Anonymous authentication/, fn ->
        Files.list(opts)
      end
    end
  end

  test "uploads once, preserves lifecycle metadata, and reuses the reference" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/files"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer #{@api_key}"]

      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert body =~ "private-pdf-bytes"
      assert body =~ "report.pdf"
      assert body =~ "application/pdf"
      assert body =~ "user_data"
      assert body =~ "expires_after[anchor]"
      assert body =~ "expires_after[seconds]"
      assert body =~ "3600"

      Req.Test.json(conn, %{
        "id" => "file-uploaded-secret",
        "object" => "file",
        "bytes" => 17,
        "created_at" => 1_783_000_000,
        "expires_at" => 1_783_003_600,
        "filename" => "report.pdf",
        "purpose" => "user_data",
        "status" => "processed"
      })
    end)

    source = ContentPart.file("private-pdf-bytes", "report.pdf", "application/pdf")

    assert {:ok, %ContentPart{} = file} =
             Files.upload(source,
               purpose: :user_data,
               expires_after: 3_600,
               api_key: @api_key,
               req_http_options: @http_opts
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

    request = %Req.Request{
      options: [context: context, model: "gpt-5", api_mod: ResponsesAPI]
    }

    body = request |> ResponsesAPI.encode_body() |> ReqLLM.Test.Helpers.json_body()

    assert [%{"content" => content}] = body["input"]

    assert Enum.any?(content, fn part ->
             part["type"] == "input_file" and part["file_id"] == "file-uploaded-secret"
           end)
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

  test "streams local paths into multipart uploads" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "req_llm_openai_files_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    path = Path.join(tmp_dir, "streamed.pdf")
    File.write!(path, "streamed-path-bytes")

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert body =~ "streamed-path-bytes"
      assert body =~ "streamed.pdf"
      Req.Test.json(conn, file_payload("file-streamed-path", "streamed.pdf"))
    end)

    assert {:ok, file} =
             Files.upload(path, api_key: @api_key, req_http_options: @http_opts)

    assert file.file_id == "file-streamed-path"
    assert file.filename == "streamed.pdf"
    assert file.media_type == "application/pdf"
  end

  test "retrieves, lists, paginates, and deletes owned files" do
    Req.Test.stub(__MODULE__, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/v1/files/file-retrieve"} ->
          Req.Test.json(conn, file_payload("file-retrieve", "retrieved.pdf"))

        {"GET", "/v1/files"} ->
          assert conn.query_params["after"] == "file-retrieve"
          assert conn.query_params["limit"] == "2"
          assert conn.query_params["order"] == "asc"
          assert conn.query_params["purpose"] == "user_data"

          Req.Test.json(conn, %{
            "object" => "list",
            "data" => [
              file_payload("file-list-1", "one.pdf"),
              file_payload("file-list-2", "two.png")
            ],
            "first_id" => "file-list-1",
            "last_id" => "file-list-2",
            "has_more" => true
          })

        {"DELETE", "/v1/files/file-retrieve"} ->
          Req.Test.json(conn, %{
            "id" => "file-retrieve",
            "object" => "file",
            "deleted" => true
          })
      end
    end)

    opts = [api_key: @api_key, req_http_options: @http_opts]

    assert {:ok, retrieved} = Files.retrieve("file-retrieve", opts)
    assert retrieved.filename == "retrieved.pdf"
    assert retrieved.media_type == "application/pdf"

    assert {:ok, %Files.Page{files: [first, second], has_more: true}} =
             Files.list(
               opts ++
                 [after: retrieved, limit: 2, order: :asc, purpose: :user_data]
             )

    assert first.file_id == "file-list-1"
    assert first.media_type == "application/pdf"
    assert second.file_id == "file-list-2"
    assert second.media_type == "image/png"

    assert {:ok, true} = Files.delete(retrieved, opts)
  end

  test "rejects foreign references before I/O and permits expired-file cleanup" do
    foreign = ContentPart.owned_file_id("file-foreign-secret", :anthropic)

    assert {:error, %ProviderFileReference{reason: :provider_mismatch} = mismatch} =
             Files.retrieve(foreign,
               api_key: @api_key,
               req_http_options: [plug: fn _conn -> flunk("unexpected request") end]
             )

    refute Exception.message(mismatch) =~ "file-foreign-secret"

    expired =
      ContentPart.owned_file_id("file-expired", :openai, expires_at: ~U[2020-01-01 00:00:00Z])

    assert {:error, %ProviderFileReference{reason: :expired}} = Files.retrieve(expired)

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "DELETE"
      assert conn.request_path == "/v1/files/file-expired"
      Req.Test.json(conn, %{"id" => "file-expired", "deleted" => true})
    end)

    assert {:ok, true} =
             Files.delete(expired, api_key: @api_key, req_http_options: @http_opts)
  end

  test "returns typed, redacted upload errors" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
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
               api_key: @api_key,
               req_http_options: @http_opts
             )

    rendered = inspect(error)

    assert Exception.message(error) =~ "unsupported file"
    refute rendered =~ "private-upload-contents"
    refute rendered =~ @api_key
    refute rendered =~ "file-provider-secret"
    refute rendered =~ "private.example"
    assert error.request_body == nil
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

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, file_payload("file-telemetry-secret", "telemetry.pdf"))
    end)

    assert {:ok, _file} =
             Files.upload(
               {:binary, "telemetry-private-bytes", "telemetry.pdf", "application/pdf"},
               api_key: @api_key,
               telemetry: [payloads: :raw],
               req_http_options: @http_opts
             )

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

  describe "file API boundaries" do
    @opts [
      api_key: @api_key,
      req_http_options: @http_opts,
      max_retries: 0,
      base_url: "http://127.0.0.1:0/v1"
    ]

    test "a malformed success fails the entire page and does not expose the payload" do
      for payload <- [
            %{"data" => "private-payload"},
            %{"data" => [file_payload("private-payload", "a.pdf"), nil]}
          ] do
        Req.Test.stub(__MODULE__, &Req.Test.json(&1, payload))
        assert {:error, %ReqLLM.Error.API.Request{status: 200} = error} = Files.list(@opts)
        assert Exception.message(error) =~ "invalid file list payload"
        assert error.response_body == %{body_type: :map}
        refute inspect(error) =~ "private-payload"
      end
    end

    test "retrieve needs a file ID and deletion needs a boolean" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{"deleted" => "true", "filename" => "private.txt"})
      end)

      assert {:error, %ReqLLM.Error.API.Request{status: 200} = error} =
               Files.retrieve("file-example", @opts)

      assert error.response_body == %{body_type: :map}
      refute inspect(error) =~ "private.txt"

      assert_raise ReqLLM.Error.API.Request, ~r/response file ID/, fn ->
        Files.retrieve!("file-example", @opts)
      end

      assert_raise ReqLLM.Error.API.Request, ~r/invalid file deletion payload/, fn ->
        Files.delete!("file-example", @opts)
      end
    end

    test "nested errors redact credentials and signed links while preserving safe context" do
      details = [
        %{
          "refresh_token" => "sensitive",
          "hint" => "https://example.invalid/private",
          "offset" => 3
        }
      ]

      body = %{"message" => "upload refused", "details" => details}

      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(422) |> Req.Test.json(body)
      end)

      error =
        assert_raise ReqLLM.Error.API.Request, fn ->
          Files.upload!({:binary, "private bytes", "file.md"}, @opts)
        end

      assert Exception.message(error) =~ "upload refused"

      assert error.response_body["details"] == [
               %{"refresh_token" => "[REDACTED]", "hint" => "[REDACTED]", "offset" => 3}
             ]

      refute inspect(error) =~ "private bytes"
      refute inspect(error) =~ "example.invalid"
      refute inspect(error) =~ "sensitive"
    end

    test "a list retains order and derives media types and expiry without a second request" do
      files = [
        %{"id" => "a", "filename" => "rows.JSONL", "expires_at" => "1900000000"},
        %{"id" => "b", "filename" => "data.csv", "expires_at" => "2030-03-17T17:46:40Z"},
        %{"id" => "c", "filename" => "photo.jpeg", "expires_at" => 99_999_999_999_999},
        %{"id" => "d", "filename" => "picture.PNG"},
        %{"id" => "e", "filename" => "animation.gif"},
        %{"id" => "f", "filename" => "image.webp"},
        %{"id" => "g", "filename" => "result.json"},
        %{"id" => "h", "filename" => "notes.txt"}
      ]

      Req.Test.expect(__MODULE__, fn conn ->
        assert URI.decode_query(conn.query_string) == %{"after" => "previous", "order" => "desc"}
        Req.Test.json(conn, %{"data" => files})
      end)

      opts =
        Keyword.merge(@opts,
          after: "previous",
          order: "desc",
          req_http_options: Map.new(@http_opts)
        )

      assert %Files.Page{files: parts, has_more: false} = Files.list!(opts)
      assert Enum.map(parts, & &1.file_id) == ~w(a b c d e f g h)

      assert Enum.map(parts, & &1.media_type) ==
               ~w(application/jsonl text/csv image/jpeg image/png image/gif image/webp application/json text/plain)

      [a, b, c | _] = parts
      assert {:ok, first} = ContentPart.provider_file_reference(a)
      assert {:ok, second} = ContentPart.provider_file_reference(b)
      assert {:ok, third} = ContentPart.provider_file_reference(c)
      assert first["expires_at"] == "2030-03-17T17:46:40Z"
      assert second["expires_at"] == first["expires_at"]
      refute third["expires_at"]
    end

    @tag :tmp_dir
    test "invalid upload sources and pagination are rejected before dispatch", %{tmp_dir: dir} do
      Req.Test.stub(__MODULE__, fn _ -> flunk("unexpected file request") end)

      for source <- [
            dir,
            Path.join(dir, "absent"),
            ContentPart.file_id("already-uploaded"),
            :invalid
          ] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{}} = Files.upload(source, @opts)
      end

      for invalid <- [
            [order: :random],
            [after: ""],
            [purpose: 12],
            [req_http_options: [:bad]],
            [req_http_options: :bad]
          ] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
                 Files.list(Keyword.merge(@opts, invalid))
      end

      for result <- [
            Files.list(:bad),
            Files.upload("file", :bad),
            Files.retrieve("id", :bad),
            Files.delete("id", :bad),
            Files.retrieve(nil, @opts),
            Files.delete("", @opts)
          ] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{}} = result
      end
    end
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

  defp sha256(data) do
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end
end

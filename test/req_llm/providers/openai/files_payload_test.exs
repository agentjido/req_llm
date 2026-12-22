defmodule ReqLLM.Providers.OpenAI.FilesPayloadTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenAI.Files

  @opts [
    api_key: "test-openai-file-key",
    req_http_options: [plug: {Req.Test, __MODULE__}],
    max_retries: 0
  ]

  describe "listed file payloads" do
    test "derive media types from extensions and keep a reported MIME type" do
      files = [
        %{"id" => "a", "filename" => "photo.JPG"},
        %{"id" => "b", "filename" => "archive.zip"},
        %{"id" => "c"},
        %{"id" => "d", "filename" => "report.bin", "mime_type" => "application/pdf"}
      ]

      Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"data" => files}))

      assert {:ok, %Files.Page{files: parts}} = Files.list(@opts)

      assert Enum.map(parts, & &1.media_type) == [
               "image/jpeg",
               "application/octet-stream",
               "application/octet-stream",
               "application/pdf"
             ]
    end

    test "ignore an expiry that is neither a unix time nor a timestamp" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "data" => [%{"id" => "a", "filename" => "a.txt", "expires_at" => 1.5}]
        })
      end)

      assert {:ok, %Files.Page{files: [part]}} = Files.list(@opts)
      assert {:ok, reference} = ContentPart.provider_file_reference(part)
      refute reference["expires_at"]
    end
  end

  describe "retrieve/2" do
    test "accepts a plain file ID content part that carries no provider reference" do
      Req.Test.stub(__MODULE__, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/v1/files/file-plain"
        Req.Test.json(conn, %{"id" => "file-plain", "filename" => "notes.md"})
      end)

      assert {:ok, file} = Files.retrieve(ContentPart.file_id("file-plain"), @opts)
      assert file.file_id == "file-plain"
      assert file.media_type == "text/markdown"
    end
  end

  describe "error responses" do
    test "use a string error as the message" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no such file"})
      end)

      assert {:error, %ReqLLM.Error.API.Request{status: 404, reason: "no such file"}} =
               Files.retrieve("file-missing", @opts)
    end

    test "fall back to a generic message when the body has none" do
      for body <- [%{"error" => %{"message" => ""}}, %{"detail" => "x"}] do
        Req.Test.stub(__MODULE__, fn conn ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(body)
        end)

        assert {:error, %ReqLLM.Error.API.Request{status: 500, reason: reason}} =
                 Files.delete("file-x", @opts)

        assert reason == "OpenAI file request failed"
      end
    end
  end

  describe "argument validation with default options" do
    test "rejects invalid sources and IDs before any request" do
      source_message =
        "OpenAI files: source must be a path, inline file ContentPart, or explicit binary tuple"

      id_message = "OpenAI files: file ID must be a non-empty string"
      file_message = "OpenAI files: file must be a file ID or file ContentPart"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^source_message}} =
               Files.upload(:invalid)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^id_message}} = Files.delete("")

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^file_message}} =
               Files.retrieve(nil)

      assert %ReqLLM.Error.Invalid.Parameter{parameter: ^source_message} =
               assert_raise(ReqLLM.Error.Invalid.Parameter, fn -> Files.upload!(:invalid) end)

      assert %ReqLLM.Error.Invalid.Parameter{parameter: ^file_message} =
               assert_raise(ReqLLM.Error.Invalid.Parameter, fn -> Files.retrieve!(nil) end)

      assert %ReqLLM.Error.Invalid.Parameter{parameter: ^id_message} =
               assert_raise(ReqLLM.Error.Invalid.Parameter, fn -> Files.delete!("") end)
    end
  end
end

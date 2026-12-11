defmodule ReqLLM.HTTP.MultipartTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Multipart
  alias ReqLLM.HTTP.Response

  defmodule UploadPlug do
    use Plug.Builder

    plug(Plug.Parsers,
      parsers: [:urlencoded, :multipart],
      pass: ["*/*"]
    )

    plug(:handle)

    def handle(conn, _opts) do
      content_length = conn |> Plug.Conn.get_req_header("content-length") |> List.first()
      content_type = conn |> Plug.Conn.get_req_header("content-type") |> List.first()

      file_info =
        case conn.params["file"] do
          %Plug.Upload{} = upload ->
            %{
              "filename" => upload.filename,
              "content_type" => upload.content_type,
              "contents" => File.read!(upload.path)
            }

          other ->
            other
        end

      payload =
        Jason.encode!(%{
          "content_length" => content_length,
          "content_type" => content_type,
          "params" => Map.drop(conn.params, ["file"]),
          "file" => file_info
        })

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, payload)
    end
  end

  describe "encode/2" do
    test "uses iodata fast-path for in-memory fields and detects MIME from filename" do
      fields = [
        {:purpose, "fine-tune"},
        {"expires_after[anchor]", "created_at"},
        {"expires_after[seconds]", 3600},
        {"file", {~s({"prompt":"hi"}), filename: "train.json"}}
      ]

      assert {:ok, content_type, iodata, content_length} =
               Multipart.encode(fields, boundary: "test-boundary-1")

      assert content_type == "multipart/form-data; boundary=test-boundary-1"
      assert is_list(iodata)

      body = IO.iodata_to_binary(iodata)
      assert byte_size(body) == content_length
      assert body =~ ~s(name="purpose"\r\n\r\nfine-tune\r\n)
      assert body =~ ~s(name="expires_after[anchor]"\r\n\r\ncreated_at\r\n)
      assert body =~ ~s(name="expires_after[seconds]"\r\n\r\n3600\r\n)
      assert body =~ ~s(name="file"; filename="train.json")
      assert body =~ "content-type: application/json\r\n"
      assert String.ends_with?(body, "--test-boundary-1--\r\n")
    end

    test "percent-escapes quotes and CRLFs in field names and filenames" do
      assert {:ok, _ct, iodata, _len} =
               Multipart.encode(
                 [{"field\"name\r\n", {"hello", filename: ~s(my"file\n.txt)}}],
                 boundary: "esc"
               )

      body = IO.iodata_to_binary(iodata)
      assert body =~ ~s(name="field%22name%0D%0A")
      assert body =~ ~s(filename="my%22file%0A.txt")
    end

    test "returns a constant-memory stream and exact content_length for %File.Stream{}" do
      tmp_dir = Path.join(System.tmp_dir!(), "reqllm_mp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      file_path = Path.join(tmp_dir, "payload.txt")
      payload = String.duplicate("chunk-line\n", 100)
      File.write!(file_path, payload)

      stream = File.stream!(file_path, 64)

      assert {:ok, content_type, {:stream, body_stream}, content_length} =
               Multipart.encode(
                 [purpose: "batch", file: stream],
                 boundary: "stream-b"
               )

      assert content_type == "multipart/form-data; boundary=stream-b"
      assert is_integer(content_length)

      chunks = Enum.to_list(body_stream)
      assert Enum.all?(chunks, &is_binary/1)

      assembled = IO.iodata_to_binary(chunks)
      assert byte_size(assembled) == content_length
      assert assembled =~ ~s(filename="payload.txt")
      assert assembled =~ "content-type: text/plain\r\n"
      assert assembled =~ payload
    end

    test "supports explicit :size on custom Enumerable streams and omits size when unknown" do
      chunks = Stream.map(["abc", "def"], & &1)

      assert {:ok, _ct1, {:stream, s1}, len1} =
               Multipart.encode([file: {chunks, filename: "a.bin", size: 6}], boundary: "b1")

      bin1 = s1 |> Enum.to_list() |> IO.iodata_to_binary()
      assert byte_size(bin1) == len1

      assert {:ok, _ct2, {:stream, s2}, nil} =
               Multipart.encode([file: {chunks, filename: "b.bin"}], boundary: "b2")

      assert s2 |> Enum.to_list() |> IO.iodata_to_binary() =~ "abcdef"

      assert {:ok, _ct3, iodata, len3} =
               Multipart.encode([file: {["abc", "def"], filename: "c.bin"}], boundary: "b3")

      assert is_list(iodata)
      assert byte_size(IO.iodata_to_binary(iodata)) == len3
    end

    test "returns Parameter error on missing file or invalid input" do
      missing = File.stream!("/nonexistent/reqllm_missing_#{System.unique_integer()}.txt")
      assert {:error, %Parameter{}} = Multipart.encode(file: missing)
      assert {:error, %Parameter{}} = Multipart.encode(file: {:invalid, size: -5})
      assert {:error, %Parameter{}} = Multipart.encode(file: {%{invalid: :map}, []})
      assert {:error, %Parameter{}} = Multipart.encode(file: {nil, []})
    end
  end

  describe "encode_form/1" do
    test "encodes keyword lists, maps, and {:form, kv} tuples" do
      assert {:ok, "application/x-www-form-urlencoded", body1, len1} =
               Multipart.encode_form(grant_type: "refresh_token", client_id: "abc def")

      assert len1 == byte_size(body1)

      assert URI.decode_query(body1) == %{
               "grant_type" => "refresh_token",
               "client_id" => "abc def"
             }

      assert {:ok, "application/x-www-form-urlencoded", body2, _len2} =
               Multipart.encode_form({:form, %{code: "123"}})

      assert body2 == "code=123"
      assert {:error, %Parameter{}} = Multipart.encode_form("not-kv")
    end
  end

  describe "Bandit multipart %File.Stream{} upload integration" do
    test "streams %File.Stream{} multipart upload with Content-Length over HTTP" do
      bandit = start_bandit(UploadPlug)
      base_url = bandit_url(bandit)

      tmp_dir = Path.join(System.tmp_dir!(), "reqllm_up_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      file_path = Path.join(tmp_dir, "hello.txt")
      file_contents = String.duplicate("0123456789abcdef", 256)
      File.write!(file_path, file_contents)

      assert {:ok, %Response{status: 200, body: decoded}} =
               Client.request(
                 method: :post,
                 url: base_url <> "/upload",
                 form_multipart: [
                   {"purpose", "assistants"},
                   {"expires_after[anchor]", "created_at"},
                   {"file", File.stream!(file_path, 512)}
                 ]
               )

      assert is_binary(decoded["content_length"])
      assert String.to_integer(decoded["content_length"]) > byte_size(file_contents)
      assert String.starts_with?(decoded["content_type"], "multipart/form-data; boundary=")
      assert decoded["params"]["purpose"] == "assistants"
      assert decoded["params"]["expires_after"] == %{"anchor" => "created_at"}
      assert decoded["file"]["filename"] == "hello.txt"
      assert decoded["file"]["content_type"] == "text/plain"
      assert decoded["file"]["contents"] == file_contents
    end

    test "sends urlencoded form payloads over HTTP" do
      bandit = start_bandit(UploadPlug)
      base_url = bandit_url(bandit)

      assert {:ok, %Response{status: 200, body: decoded}} =
               Client.request(
                 method: :post,
                 url: base_url <> "/token",
                 form: [grant_type: "authorization_code", code: "secret+1"]
               )

      assert decoded["content_type"] == "application/x-www-form-urlencoded"
      assert decoded["params"] == %{"grant_type" => "authorization_code", "code" => "secret+1"}
    end
  end

  defp start_bandit(plug) do
    start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
  end

  defp bandit_url(bandit) do
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    "http://127.0.0.1:#{port}"
  end
end

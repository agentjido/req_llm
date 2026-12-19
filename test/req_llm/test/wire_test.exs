defmodule ReqLLM.Test.WireTest do
  use ExUnit.Case, async: false

  alias ReqLLM.{Response, StreamChunk, StreamResponse}
  alias ReqLLM.Test.{Env, Transcript, WebSocketFixture, Wire, WireSession}

  @model "anthropic:claude-haiku-4-5-20251001"
  @prompt "Reply with only the two uppercase letters OK."
  @object "Return the number seven in the field n."
  @schema [n: [type: :integer, required: true]]

  setup do
    Env.isolate!(
      ~w(REQ_LLM_FIXTURES_MODE REQ_LLM_FIXTURE_RECORD_ROOT REQ_LLM_FIXTURE_REPLAY_ROOT REQ_LLM_FIXTURE_FORMAT REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK)
    )

    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
    System.put_env("REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK", "0")
    :ok
  end

  test "the same public text and object inputs work buffered and streamed" do
    opts = [max_tokens: 16, fixture: "wire_text"]
    assert {:ok, text} = ReqLLM.generate_text(@model, @prompt, opts)
    assert Response.text(text) == "OK"

    assert {:ok, stream} =
             ReqLLM.stream_text(@model, @prompt, max_tokens: 16, fixture: "wire_text_sse")

    assert {:ok, streamed} = StreamResponse.to_response(stream)
    assert Response.text(streamed) == "OK"
    assert streamed.usage.input_tokens == text.usage.input_tokens

    assert {:ok, result} =
             ReqLLM.generate_object(@model, @object, @schema,
               max_tokens: 72,
               fixture: "wire_object"
             )

    assert Response.object(result) == %{"n" => 7}

    assert {:ok, stream} =
             ReqLLM.stream_object(@model, @object, @schema,
               max_tokens: 72,
               fixture: "wire_object_sse"
             )

    assert {:ok, result} = StreamResponse.to_response(stream)
    assert Response.object(result) == %{"n" => 7}
  end

  @tag :tmp_dir
  test "Finch replay checks the current prompt and keeps the original chunks", %{tmp_dir: root} do
    alias ReqLLM.Streaming.Fixtures.HTTPContext

    model = ReqLLM.model!(@model)
    source = ReqLLM.Test.FixturePath.file(model, "wire_text_sse") |> Transcript.read!()
    request = source.request
    chunks = Transcript.data_chunks(source)

    http =
      HTTPContext.new(request.url, :post, request.headers)
      |> HTTPContext.update_response(200, Map.new(source.response_meta.headers))

    System.put_env("REQ_LLM_FIXTURE_FORMAT", "wire")
    System.put_env("REQ_LLM_FIXTURE_RECORD_ROOT", root)
    path = ReqLLM.Test.FixturePath.file_under(root, model, "stream")

    assert :ok =
             ReqLLM.Step.Fixture.Backend.save_streaming_fixture(
               http,
               path,
               request.canonical_json,
               model,
               chunks
             )

    assert Transcript.data_chunks(Transcript.read!(path)) == chunks
    System.put_env("REQ_LLM_FIXTURE_REPLAY_ROOT", root)
    assert {:ok, stream} = ReqLLM.stream_text(@model, @prompt, max_tokens: 16, fixture: "stream")
    assert StreamResponse.text(stream) == "OK"

    assert {:error, {:http_streaming_failed, {:fixture_mismatch, :canonical_json}}} =
             ReqLLM.stream_text(@model, "different", max_tokens: 16, fixture: "stream")
  end

  test "tool arguments survive replay without running the tool" do
    tool =
      ReqLLM.tool(
        name: "emit_number",
        description: "Return one integer.",
        parameter_schema: @schema,
        callback: fn _ -> flunk("must not execute") end
      )

    assert {:ok, result} =
             ReqLLM.generate_text(@model, "Call emit_number with n equal to 7.",
               max_tokens: 96,
               tools: [tool],
               tool_choice: %{type: "tool", name: "emit_number"},
               fixture: "wire_tool"
             )

    assert result.finish_reason == :tool_calls
    assert [%{function: %{name: "emit_number", arguments: args}}] = Response.tool_calls(result)
    assert Jason.decode!(args) == %{"n" => 7}
  end

  @tag :tmp_dir
  test "the opt-in recorder captures original bytes before Req decodes JSON", %{tmp_dir: root} do
    model = ReqLLM.model!(@model)
    source = ReqLLM.Test.FixturePath.file(model, "wire_text") |> Transcript.read!()
    bytes = Transcript.joined_data(source) <> "\n"
    System.put_env("REQ_LLM_FIXTURE_RECORD_ROOT", root)
    System.put_env("REQ_LLM_FIXTURE_FORMAT", "wire")
    System.put_env("REQ_LLM_FIXTURES_MODE", "record")
    opts = [fixture: "probe", max_tokens: 16, api_key: "fixture-only"]

    adapter = fn req ->
      {req,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}, {"set-cookie", "private"}],
         body: bytes
       )}
    end

    assert {:ok, _} =
             ReqLLM.generate_text(@model, @prompt, opts ++ [req_http_options: [adapter: adapter]])

    path = ReqLLM.Test.FixturePath.file_under(root, model, "probe")
    assert Transcript.joined_data(Transcript.read!(path)) == bytes
    refute File.read!(path) =~ "fixture-only"
    refute File.read!(path) =~ "set-cookie"
    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
    System.put_env("REQ_LLM_FIXTURE_REPLAY_ROOT", root)
    assert {:ok, result} = ReqLLM.generate_text(@model, @prompt, opts)
    assert Response.text(result) == "OK"
  end

  test "video capture removes expiring links before writing" do
    body = ~s({"task":{"content":{"url":"https://host/media?sig=secret"}}})
    assert {safe, ["/task/content/url"]} = ReqLLM.Test.VideoFixture.sanitize(body)
    assert Jason.decode!(safe)["task"]["content"]["url"] == "https://fixture.invalid/video.mp4"
  end

  test "HTTP retains exact bytes and checks stream and request identity" do
    req =
      Wire.request(
        :post,
        "https://example.test",
        [{"authorization", "Bearer hidden"}, {"anthropic-version", "v1"}],
        ~s({"n":1})
      )

    assert req["headers"] == %{"anthropic-version" => "v1"}
    data = ["{ \"n\":", "  1 }\n"]
    doc = Wire.http("openai:test", req, 200, [], data, true)
    transcript = doc |> Jason.encode!() |> Transcript.from_json!()
    assert Transcript.data_chunks(transcript) == data
    assert Transcript.to_map(transcript) == doc
    assert :ok = Wire.verify!(transcript, "openai:test", req, true)

    for changed <- [
          %{req | "method" => "GET"},
          %{req | "headers" => %{}},
          %{req | "canonical_json" => %{"n" => 1.0}}
        ] do
      assert_raise RuntimeError, ~r/request mismatch/, fn ->
        Wire.verify!(transcript, "openai:test", changed, true)
      end
    end

    assert_raise RuntimeError, fn -> Wire.verify!(transcript, "openai:test", req, false) end
    assert_raise RuntimeError, fn -> Wire.verify!(transcript, "openai:other", req, true) end
    assert_raise RuntimeError, fn -> Wire.decode!(put_in(doc, ["response", "lengths"], [2])) end
    assert_raise RuntimeError, fn -> Wire.decode!(put_in(doc, ["response", "raw"], "{}")) end
    assert_raise RuntimeError, fn -> Wire.http(@model, req, 200, [], ["data: {}\n\n"], true) end
  end

  test "multipart boundaries may rotate but the same number of bytes can still change" do
    make = fn boundary, file ->
      Wire.request(
        :post,
        "https://example.test",
        [{"content-type", "multipart/form-data; boundary=" <> boundary}],
        ["--", boundary, "\r\n\r\n", file, "\r\n--", boundary, "--"]
      )
    end

    assert make.("one", <<255, 0>>) == make.("two", <<255, 0>>)
    refute make.("one", <<255, 0>>) == make.("two", <<255, 1>>)
    assert Wire.bytes!(Wire.payload(<<255, 0>>)) == <<255, 0>>
  end

  @tag :tmp_dir
  test "recording needs a separate root and refuses secrets or replacement", %{tmp_dir: root} do
    path = Path.join(root, "fixture.json")
    assert_raise RuntimeError, fn -> Wire.write!(path, %{}) end
    System.put_env("REQ_LLM_FIXTURE_RECORD_ROOT", root)
    assert_raise RuntimeError, fn -> Wire.payload(~s({"api_key":"hidden"})) end

    assert_raise RuntimeError, fn ->
      Wire.request(:get, "https://example.test?api%5Fkey=secret", [], nil)
    end

    assert_raise RuntimeError, fn ->
      Wire.write!(path, %{url: "https://host/file?X-Amz-Signature=hidden"})
    end

    refute File.exists?(path)
    assert :ok = Wire.write!(path, %{"ok" => true})
    assert_raise RuntimeError, fn -> Wire.write!(path, %{}) end
    assert Jason.decode!(File.read!(path)) == %{"ok" => true}
  end

  test "an HTTP/2 session keeps unsigned binary frames ordered" do
    alias ReqLLM.Bedrock.BidiStream
    model = "amazon_bedrock:amazon.nova-sonic-v1:0"
    send_frame = BidiStream.build_inner(%{"event" => %{"sessionStart" => %{}}})
    event = %{"event" => %{"textOutput" => %{"content" => "hi"}}}
    receive_frame = BidiStream.build_inner(event)
    messages = [{"client", "binary", send_frame}, {"server", "binary", receive_frame}]

    doc =
      WireSession.encode(model, "http2_duplex", messages) |> Jason.encode!() |> Jason.decode!()

    assert ^messages = WireSession.decode!(doc, model, "http2_duplex")
    assert {[^event], ""} = BidiStream.decode_inbound(receive_frame)

    assert_raise RuntimeError, ~r/signed HTTP/, fn ->
      WireSession.encode(model, "http2_duplex", [{"client", "binary", ":chunk-signature"}])
    end

    assert_raise RuntimeError, fn ->
      WireSession.decode!(Map.update!(doc, "frames", &Enum.reverse/1), model, "http2_duplex")
    end
  end

  test "Nova Sonic plays a split frame only after the matching audio input" do
    alias ReqLLM.Bedrock.{BidiStream, NovaSonic}
    alias ReqLLM.Test.BedrockFixture

    id = "amazon.nova-2-sonic-v1:0"
    pcm = <<1, 0, 2, 0>>
    input = BidiStream.build_inner(NovaSonic.audio_input("p", "c", pcm))
    event = %{"event" => %{"textOutput" => %{"content" => "hello"}}}
    <<left::binary-size(7), right::binary>> = BidiStream.build_inner(event)

    doc =
      WireSession.encode("amazon_bedrock:" <> id, "http2_duplex", [
        {"client", "binary", input},
        {"server", "binary", left},
        {"server", "binary", right}
      ])

    BedrockFixture.replay(id, doc, fn conn ->
      session = %NovaSonic.Session{conn: conn, prompt_name: "p", audio_content_name: "c"}
      assert {:error, :expected_send} = NovaSonic.next(session)
      assert {:error, :fixture_mismatch} = NovaSonic.send_audio(session, <<1, 0, 3, 0>>)
      assert :ok = NovaSonic.send_audio(session, pcm)
      assert {:ok, {"textOutput", %{"content" => "hello"}}} = NovaSonic.next(session)
      assert :halt = NovaSonic.next(session)
    end)

    assert_raise RuntimeError, ~r/Unconsumed Bedrock frames/, fn ->
      BedrockFixture.replay(id, doc, fn _conn -> :ok end)
    end
  end

  test "canonical streams retain the terminal chunk and usage" do
    chunks = [
      StreamChunk.text("abc"),
      StreamChunk.meta(%{terminal?: true, finish_reason: :stop, usage: %{output_tokens: 1}})
    ]

    doc = WireSession.chunks("local:test", chunks) |> Jason.encode!() |> Jason.decode!()
    assert ^chunks = WireSession.replay_chunks(doc, "local:test")
  end

  test "a stream cannot silently drop an error or change metadata types" do
    assert_raise FunctionClauseError, fn ->
      WireSession.chunks("local:test", [StreamChunk.text("partial"), {:error, :timeout}])
    end

    assert_raise RuntimeError, ~r/Unsupported stream chunk fields/, fn ->
      WireSession.chunks("local:test", [StreamChunk.meta(%{unknown: :custom})])
    end
  end

  @tag :tmp_dir
  test "a local Responses socket replays the original text frames", %{tmp_dir: root} do
    model = "openai:gpt-4o-mini"
    path = ReqLLM.Test.FixturePath.file_under(root, ReqLLM.model!(model), "turn")
    System.put_env("REQ_LLM_FIXTURE_RECORD_ROOT", root)
    System.put_env("REQ_LLM_FIXTURE_REPLAY_ROOT", root)

    doc =
      WireSession.encode(model, "websocket", [
        {"client", "text", ~s({"type":"response.create","model":"gpt-4o-mini","input":"hi"})},
        {"server", "text", ~s({ "type": "response.created","response":{"id":"one"}})},
        {"client", "text",
         ~s({"type":"response.create","model":"gpt-4o-mini","input":"next","previous_response_id":"one"})},
        {"server", "text", ~s({"type":"response.completed","response":{"id":"two"}})}
      ])

    Wire.write!(path, doc)

    WebSocketFixture.run(model, "turn", fn conn ->
      WebSocketFixture.create(conn, %{"input" => "hi"})
      assert %{"response" => %{"id" => id}} = WebSocketFixture.next(conn)
      WebSocketFixture.create(conn, %{"input" => "next", "previous_response_id" => id})
      assert %{"response" => %{"id" => "two"}} = WebSocketFixture.next(conn)
    end)
  end
end

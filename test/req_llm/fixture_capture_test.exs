defmodule ReqLLM.FixtureCaptureTest do
  use ExUnit.Case, async: false

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.StreamServer
  alias ReqLLM.Test.Billing.{Capture, Run}

  @moduletag :tmp_dir

  @model %LLMDB.Model{provider: :test, id: "test-model"}

  @sensitive_headers [
    {"Authorization", "Bearer sk-secret"},
    {"x-api-key", "secret-api-key"},
    {"Xi-Api-Key", "secret-elevenlabs"},
    {"Proxy-Authorization", "secret-proxy"},
    {"X-Goog-Api-Key", "secret-goog-key"},
    {"x-amz-security-token", "secret-amz-token"},
    {"anthropic-api-key", "secret-anthropic-key"},
    {"openai-api-key", "secret-openai-key"},
    {"x-auth-token", "secret-auth-token"},
    {"bearer", "secret-bearer-token"},
    {"api-key", "secret-generic-api-key"},
    {"access-token", "secret-access-token"},
    {"cookie", "session=secret-cookie"},
    {"set-cookie", "session=secret-set-cookie"},
    {"anthropic-organization-id", "secret-anthropic-org"},
    {"openai-organization", "secret-openai-org"},
    {"user-agent", "req_llm"}
  ]

  setup %{tmp_dir: tmp_dir} do
    {:ok, path: Path.join(tmp_dir, "fixture.json")}
  end

  defmodule BufferedFixtures do
    def maybe_replay_buffered(request, []) do
      adapter = fn _ ->
        case request.private.scenario do
          :ok -> {:ok, Response.new(status: 200, body: "from adapter")}
          _ -> {:error, :missing_credentials}
        end
      end

      {:live, Request.put_option(request, :adapter, adapter)}
    end

    def maybe_record_buffered(_request, response), do: send(self(), {:recorded, response.body})

    def maybe_fallback_credential_error(request, %{cause: :missing_credentials}) do
      if request.private.scenario == :recover,
        do: {:replay, Response.new(status: 200, body: "from fixture")},
        else: :no_fallback
    end
  end

  test "buffered execution records once and only recovers with a matching fixture" do
    ReqLLM.TestSupport.ApplicationConfig.put_env(fixture_capture_backend: BufferedFixtures)

    run = fn scenario ->
      Request.new(
        url: "https://offline.invalid",
        retry: false,
        private: %{scenario: scenario, req_llm_model: @model, telemetry_original_opts: []},
        post_decode: fn body -> body <> " decoded" end
      )
      |> ReqLLM.Runtime.execute_prepared(:infinity)
    end

    assert {:ok, "from adapter decoded"} = run.(:ok)
    assert_received {:recorded, "from adapter"}
    assert {:ok, "from fixture decoded"} = run.(:recover)
    assert {:error, %{cause: :missing_credentials}} = run.(:missing)
    refute_received {:recorded, _}
  end

  describe "buffered billing redaction" do
    test "redacts all sensitive headers in request_meta and written fixtures", %{path: path} do
      request = buffered_request(@model, @sensitive_headers, path, %{"model" => "m"})
      response = Response.new(status: 200, headers: [], body: %{"ok" => true})

      meta = FixtureCapture.request_meta(:billing, request, %{"model" => "m"})

      for {key, secret} <- @sensitive_headers, key != "user-agent" do
        key_down = String.downcase(key)
        assert meta.headers[key_down] == "[REDACTED:#{key_down}]"
        refute inspect(meta.headers) =~ secret
      end

      assert meta.headers["user-agent"] == "req_llm"
      assert {^request, ^response} = FixtureCapture.record(:billing, request, response)

      file = File.read!(path)
      decoded = Jason.decode!(file)
      request_headers = decoded["request"]["headers"]

      for {key, secret} <- @sensitive_headers, key != "user-agent" do
        key_down = String.downcase(key)
        assert request_headers[key_down] == "[REDACTED:#{key_down}]"
        refute file =~ secret
      end

      assert request_headers["user-agent"] == "req_llm"
    end
  end

  describe "streamed capture" do
    test "StreamServer does not save a stream that fails with an HTTP status", %{path: path} do
      context = stream_context(@sensitive_headers, nil, [])

      server =
        start_server(
          model: @model,
          fixture_path: path,
          fixture_backend: FixtureCapture
        )

      :ok = StreamServer.set_fixture_context(server, context, %{})
      StreamServer.http_event(server, {:status, 500})
      StreamServer.http_event(server, {:headers, []})
      StreamServer.http_event(server, {:data, "{\"error\":\"boom\"}"})
      StreamServer.http_event(server, :done)
      assert {:ok, %{finish_reason: :error}} = StreamServer.await_metadata(server, 1_000)

      refute File.exists?(path)
    end
  end

  describe "stream_observer/3" do
    test "returns a no-op observer when path is nil or backend is unavailable", %{path: path} do
      context = stream_context([{"content-type", "application/json"}], 200, [])
      finch_request = Finch.build(:post, "https://api.example.test/v1/responses", [], "{}")

      nil_observer = FixtureCapture.stream_observer(nil, context, finch_request)
      assert :ok == nil_observer.(:request)
      assert :ok == nil_observer.({:data, "chunk"})

      missing_observer =
        FixtureCapture.stream_observer(
          path,
          context,
          finch_request,
          ReqLLM.FixtureCaptureTest.MissingBackend
        )

      assert :ok == missing_observer.(:request)
      assert :ok == missing_observer.(:done)
    end

    test "dispatches stream events through ReqLLM.FixtureCapture", %{tmp_dir: tmp_dir} do
      dir = Path.join(tmp_dir, "billing_stream_observer")
      Run.create!(dir, [], budget_micros: 1_000, max_requests: 5)
      attempt = Run.reserve!(dir, %{case_id: "stream_observer_case"}, 100)
      fixture_path = Path.join([dir, "transcripts", "#{attempt["fixture"]}.json"])

      context =
        HTTPContext.new("https://api.example.test/v1/responses", :post, %{
          "authorization" => "Bearer sk-stream-secret",
          "user-agent" => "req_llm"
        })

      finch_request =
        Finch.build(
          :post,
          "https://api.example.test/v1/responses",
          [{"content-type", "application/json"}],
          Jason.encode!(%{"model" => "gpt-5", "stream" => true})
        )

      with_billing_run_env(dir, fn ->
        observer = FixtureCapture.stream_observer(fixture_path, context, finch_request)

        assert :ok == observer.(:request)
        assert :ok == observer.({:status, 200})
        assert :ok == observer.({:data, "data: ok\n\n"})
        assert :ok == observer.(:done)
      end)

      raw_records = Run.records(dir, "raw.jsonl")
      stream_records = Run.records(dir, "stream_events.jsonl")

      assert Enum.map(raw_records, & &1["kind"]) == [
               "request_started",
               "transport_event",
               "transport_event"
             ]

      [started | _] = raw_records
      assert started["url"] == "https://api.example.test/v1/responses"
      assert started["body"] == %{"model" => "gpt-5", "stream" => true}
      assert started["headers"]["user-agent"] == "req_llm"
      refute File.read!(Path.join(dir, "raw.jsonl")) =~ "sk-stream-secret"

      assert [
               %{
                 "kind" => "wire_chunk",
                 "sequence" => 0,
                 "payload_b64" => payload_b64
               }
             ] = stream_records

      assert Base.decode64!(payload_b64) == "data: ok\n\n"
    end
  end

  describe "websocket capture" do
    test "record(:websocket, path, frames) creates directories and writes responses_websocket_v1 JSON",
         %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "nested", "ws", "session.json"])

      frames = [
        %{"direction" => "client", "event" => %{"type" => "response.create", "model" => "gpt-5"}},
        %{"direction" => "server", "event" => %{"type" => "response.completed", "id" => "resp_1"}}
      ]

      assert :ok == FixtureCapture.record(:websocket, path, frames)
      assert File.exists?(path)

      raw = File.read!(path)
      assert String.ends_with?(raw, "\n")

      expected = %{
        "format" => "responses_websocket_v1",
        "request" => %{"url" => "wss://api.openai.com/v1/responses"},
        "frames" => frames
      }

      assert raw == Jason.encode!(expected, pretty: true) <> "\n"
      assert Jason.decode!(raw) == expected
    end
  end

  describe "billing buffered_started/2 redaction" do
    test "redacts all sensitive headers before appending to raw.jsonl", %{tmp_dir: tmp_dir} do
      dir = Path.join(tmp_dir, "billing_buffered_started")
      Run.create!(dir, [], budget_micros: 1_000, max_requests: 5)
      attempt = Run.reserve!(dir, %{case_id: "buffered_started_redaction"}, 100)
      fixture_path = Path.join([dir, "transcripts", "#{attempt["fixture"]}.json"])

      request = buffered_request(@model, @sensitive_headers, fixture_path, %{"model" => "m"})

      with_billing_run_env(dir, fn ->
        assert :ok == Capture.buffered_started(fixture_path, request)
      end)

      raw_text = File.read!(Path.join(dir, "raw.jsonl"))
      assert [record] = Run.records(dir, "raw.jsonl")
      assert record["kind"] == "request_started"
      assert record["headers"]["user-agent"] == "req_llm"

      for {key, secret} <- @sensitive_headers, key != "user-agent" do
        key_down = String.downcase(key)
        refute raw_text =~ secret

        assert record["headers"][key_down] in [
                 "[REDACTED]",
                 "[REDACTED:#{key_down}]"
               ]
      end
    end
  end

  describe "production short-circuit when fixture_capture_backend is nil" do
    test "short-circuits capture hooks while keeping header redaction active", %{path: path} do
      request = buffered_request(@model, @sensitive_headers, path, %{"model" => "m"})
      response = Response.new(status: 200, headers: [], body: %{"ok" => true})
      context = stream_context(@sensitive_headers, 200, [])
      finch_request = Finch.build(:post, "https://api.example.test/v1/responses", [], "{}")

      facts = %{
        fixture_path: path,
        http_context: context,
        canonical_json: %{},
        model: @model,
        raw_iodata: ["chunk"],
        raw_bytes: 5,
        fixture_saved?: false
      }

      with_fixture_backend(nil, fn ->
        assert length(FixtureCapture.sensitive_header_keys()) == length(@sensitive_headers) - 1
        redacted = FixtureCapture.redact_headers(@sensitive_headers)
        assert redacted["authorization"] == "[REDACTED:authorization]"
        assert redacted["user-agent"] == "req_llm"

        assert FixtureCapture.attach_fixture(request, @model, fixture: "basic") == request
        assert FixtureCapture.maybe_replay_buffered(request, model: @model) == :no_fixture
        assert FixtureCapture.maybe_record_buffered(request, response) == :ok
        assert FixtureCapture.maybe_fallback_credential_error(request, :err) == :no_fallback
        assert FixtureCapture.capture_canonical_json(request) == nil
        assert FixtureCapture.save_streaming_fixture(context, path, %{}, @model, ["a"]) == :ok
        assert FixtureCapture.observe_stream_event(path, context, %{}, :request) == :ok
        assert FixtureCapture.stream_observer(path, context, finch_request).(:request) == :ok
        assert FixtureCapture.capture_chunk(path, [], 0, "chunk") == {[], 0}
        assert FixtureCapture.save_stream(facts) == false
        assert FixtureCapture.record(:buffered, path, %{}, request, response) == :ok
        assert FixtureCapture.record(:stream, path, %{}, context, @model, ["a"]) == :ok
        assert FixtureCapture.record(:billing, request, response) == {request, response}
        assert FixtureCapture.record(:websocket, path, []) == :ok
        assert FixtureCapture.request_meta(:buffered, request, %{}) == %{}
        assert FixtureCapture.response_meta(:buffered, response) == %{}
        refute File.exists?(path)
      end)
    end
  end

  defp stream_context(headers, status, resp_headers) do
    context = HTTPContext.new("https://api.example.test:8443/v1/stream", :post, Map.new(headers))

    case status do
      nil -> context
      status -> HTTPContext.update_response(context, status, Map.new(resp_headers))
    end
  end

  defp buffered_request(model, headers, path, canonical) do
    Request.new(
      method: :post,
      url: "https://api.example.test/v1/chat/completions?x=1",
      headers: headers,
      options: %{},
      private: %{
        req_llm_model: model,
        llm_fixture_path: path,
        llm_canonical_json: canonical
      }
    )
  end

  defp with_billing_run_env(dir, fun) do
    previous = System.get_env("REQ_LLM_BILLING_RUN")
    System.put_env("REQ_LLM_BILLING_RUN", dir)

    try do
      fun.()
    after
      if is_nil(previous) do
        System.delete_env("REQ_LLM_BILLING_RUN")
      else
        System.put_env("REQ_LLM_BILLING_RUN", previous)
      end
    end
  end

  defp with_fixture_backend(backend, fun) do
    previous = Application.get_env(:req_llm, :fixture_capture_backend)

    if is_nil(backend) do
      Application.delete_env(:req_llm, :fixture_capture_backend)
    else
      Application.put_env(:req_llm, :fixture_capture_backend, backend)
    end

    try do
      fun.()
    after
      if is_nil(previous) do
        Application.delete_env(:req_llm, :fixture_capture_backend)
      else
        Application.put_env(:req_llm, :fixture_capture_backend, previous)
      end
    end
  end
end

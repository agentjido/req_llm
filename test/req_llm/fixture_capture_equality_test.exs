defmodule ReqLLM.FixtureCaptureEqualityTest.OldCapture do
  @moduledoc false

  import ReqLLM.Debug, only: [dbug: 2]

  require Logger
  require ReqLLM.Debug, as: Debug

  def save_streaming_fixture(
        %ReqLLM.Streaming.Fixtures.HTTPContext{} = http_context,
        path,
        canonical_json,
        model,
        chunks
      ) do
    if path do
      encode_info = %{canonical_json: canonical_json}
      save_fixture_with_chunks(path, encode_info, http_context, model, chunks)
    else
      :ok
    end
  end

  defp streaming_response?(%Req.Response{headers: headers, body: body}) do
    content_type_streaming =
      Enum.any?(headers, fn {k, v} ->
        k_lower = String.downcase(k)
        v_string = if is_list(v), do: Enum.join(v, "; "), else: v
        k_lower == "content-type" and String.contains?(v_string, "text/event-stream")
      end)

    body_streaming = match?(%Stream{}, body) or is_function(body)

    content_type_streaming or body_streaming
  end

  defp buffered_response?(%Req.Request{options: %{decode_body: false}}, %Req.Response{body: body})
       when is_binary(body),
       do: true

  defp buffered_response?(_req, _resp), do: false

  def save_fixture(path, encode_info, %Req.Request{} = req, %Req.Response{} = resp) do
    dbug(fn -> "[Fixture] Saving to #{Path.relative_to_cwd(path)}" end, component: :fixtures)
    Logger.debug("Fixture saving: path=#{Path.relative_to_cwd(path)}")

    model = req.private[:req_llm_model]
    model_spec = "#{model.provider}:#{model.provider_model_id || model.id}"

    dbug(fn -> "[Fixture] Model: #{model_spec}" end, component: :fixtures)
    Logger.debug("Fixture model_spec: #{model_spec}")

    if streaming_response?(resp) and req.private[:real_time_stream] == nil and
         not buffered_response?(req, resp) do
      raise """
      Legacy streaming path detected in RECORD mode for #{path}
      This should not happen - all streaming should use :real_time_stream/StreamServer.
      If you see this, there's a code path that still uses Req SSE streaming.
      """
    end

    request_meta = %{
      method: to_string(req.method),
      url: URI.to_string(req.url),
      headers: mapify_headers(req.headers),
      canonical_json: encode_info.canonical_json
    }

    response_meta = %{
      status: resp.status,
      headers: resp.headers |> Enum.to_list()
    }

    Logger.debug("Fixture request: method=#{request_meta.method}, url=#{request_meta.url}")
    Logger.debug("Fixture response: status=#{response_meta.status}")

    body = Jason.encode!(encode_body(resp.body))
    body_size = byte_size(body)

    Logger.debug("Fixture recording non-streaming response, body_size=#{body_size}")

    result =
      try do
        ReqLLM.Test.VCR.record(path,
          provider: model.provider,
          model: model_spec,
          request: request_meta,
          response: response_meta,
          body: body
        )
      rescue
        e ->
          Logger.error("VCR.record exception: #{Exception.format(:error, e, __STACKTRACE__)}")
          reraise e, __STACKTRACE__
      end

    case result do
      :ok ->
        dbug(
          fn ->
            "[Fixture] Saved successfully (non-streaming) → #{Path.relative_to_cwd(path)}"
          end,
          component: :fixtures
        )

        Logger.debug("Fixture saved successfully → #{Path.relative_to_cwd(path)}")

      {:error, reason} ->
        dbug(
          fn -> "[Fixture] ERROR saving (non-streaming): #{inspect(reason)}" end,
          component: :fixtures
        )

        case reason do
          %FunctionClauseError{} = e ->
            Logger.error("FunctionClauseError in VCR.record: #{Exception.message(e)}")
            Logger.error("Module: #{e.module}, Function: #{e.function}, Arity: #{e.arity}")

          _ ->
            Logger.error("Fixture save failed: #{inspect(reason)}")
        end

        raise "Fixture save failed for #{Path.relative_to_cwd(path)}: #{inspect(reason)}"
    end
  end

  defp save_fixture_with_chunks(
         path,
         encode_info,
         %ReqLLM.Streaming.Fixtures.HTTPContext{} = http_context,
         model,
         chunks
       )
       when is_list(chunks) do
    model_spec = "#{model.provider}:#{model.provider_model_id || model.id}"

    request_meta = %{
      method: String.upcase(to_string(http_context.method)),
      url: http_context.url,
      headers: http_context.req_headers || %{},
      canonical_json: encode_info.canonical_json
    }

    headers =
      case http_context.resp_headers do
        h when is_map(h) -> Enum.to_list(h)
        h when is_list(h) -> h
        _ -> []
      end

    response_meta = %{
      status: http_context.status || 200,
      headers: headers
    }

    if chunks in [nil, []] do
      raise "Fixture save failed for #{Path.relative_to_cwd(path)}: no chunks provided"
    else
      {:ok, collector} = ReqLLM.Test.ChunkCollector.start_link()

      Enum.each(chunks, fn chunk ->
        binary = if is_binary(chunk), do: chunk, else: inspect(chunk)
        ReqLLM.Test.ChunkCollector.add_chunk(collector, binary)
      end)

      case ReqLLM.Test.VCR.record(path,
             provider: model.provider,
             model: model_spec,
             request: request_meta,
             response: response_meta,
             collector: collector
           ) do
        :ok ->
          dbug(
            fn -> "[Fixture] Saved successfully (streaming) → #{Path.relative_to_cwd(path)}" end,
            component: :fixtures
          )

          Logger.debug("Saved Transcript fixture (chunks) → #{Path.relative_to_cwd(path)}")

        {:error, reason} ->
          dbug(fn -> "[Fixture] ERROR saving: #{inspect(reason)}" end, component: :fixtures)
          Logger.error("Fixture save failed: #{inspect(reason)}")
          raise "Fixture save failed for #{Path.relative_to_cwd(path)}: #{inspect(reason)}"
      end
    end
  end

  defp mapify_headers(headers) do
    headers
    |> Map.new(fn {k, v} -> {k, v} end)
    |> sanitize_headers()
  end

  defp sanitize_headers(headers) do
    sensitive_keys = [
      "authorization",
      "x-api-key",
      "x-goog-api-key",
      "x-amz-security-token",
      "anthropic-api-key",
      "openai-api-key",
      "x-auth-token",
      "bearer",
      "api-key",
      "access-token",
      "cookie",
      "set-cookie",
      "anthropic-organization-id",
      "openai-organization"
    ]

    Enum.reduce(headers, %{}, fn {key, value}, acc ->
      normalized_key = String.downcase(to_string(key))

      sanitized_value =
        if normalized_key in sensitive_keys, do: ["[REDACTED:#{normalized_key}]"], else: value

      Map.put(acc, key, sanitized_value)
    end)
  end

  defp encode_body(bin) when is_binary(bin), do: %{"b64" => Base.encode64(bin)}
  defp encode_body(other), do: other

  def buffered_response({request, response}) do
    path = request.private[:llm_fixture_path]

    if path && not File.exists?(path) do
      model = request.private[:req_llm_model]
      raw = if is_binary(response.body), do: response.body, else: Jason.encode!(response.body)

      :ok =
        ReqLLM.Test.VCR.record(path,
          provider: model.provider,
          model: "#{model.provider}:#{model.provider_model_id || model.id}",
          request: %{
            method: to_string(request.method),
            url: URI.to_string(request.url),
            headers: request.headers,
            canonical_json: request.private[:llm_canonical_json] || %{}
          },
          response: %{status: response.status, headers: Enum.to_list(response.headers)},
          body: raw
        )
    end

    {request, response}
  end

  def finalize_stream_with_fixture(state) do
    Debug.dbug(
      fn ->
        "finalize_stream_with_fixture: fixture_path=#{inspect(state.fixture_path)}, has_http_context=#{inspect(state.http_context != nil)}, has_canonical_json=#{inspect(state.canonical_json != nil)}, already_saved=#{state.fixture_saved?}"
      end,
      component: :stream_server
    )

    if state.fixture_path && state.http_context && state.canonical_json && !state.fixture_saved? do
      Debug.dbug(
        fn ->
          "Attempting to save streaming fixture to #{Path.relative_to_cwd(state.fixture_path)}"
        end,
        component: :stream_server
      )

      try do
        fixture_backend = state.fixture_backend

        case Code.ensure_loaded(fixture_backend) do
          {:module, ^fixture_backend} ->
            Debug.dbug(
              fn -> "Calling save_streaming_fixture with #{state.raw_bytes} bytes..." end,
              component: :stream_server
            )

            iodata = Enum.reverse(state.raw_iodata)

            fixture_backend.save_streaming_fixture(
              state.http_context,
              state.fixture_path,
              state.canonical_json,
              state.model,
              iodata
            )

            Debug.dbug("save_streaming_fixture completed", component: :stream_server)

          {:error, _} ->
            Debug.dbug("Could not load ReqLLM.Step.Fixture.Backend", component: :stream_server)
            :ok
        end
      rescue
        error ->
          Debug.dbug(fn -> "Error saving fixture: #{inspect(error)}" end,
            component: :stream_server
          )

          Logger.warning("Failed to save streaming fixture: #{inspect(error)}")
          reraise error, __STACKTRACE__
      end

      state = %{state | fixture_saved?: true}
      Debug.dbug("Fixture marked as saved", component: :stream_server)
      finalize_stream(state)
    else
      Debug.dbug("Skipping fixture save - missing requirements or already saved",
        component: :stream_server
      )

      finalize_stream(state)
    end
  end

  def capture_data_chunk(chunk, state) do
    state =
      if state.fixture_path && is_binary(chunk) do
        new_bytes = state.raw_bytes + byte_size(chunk)

        if new_bytes > 100_000_000 and state.raw_bytes <= 100_000_000 do
          Logger.warning(
            "Streaming fixture exceeded 100MB at #{state.fixture_path} - consider reviewing test data size"
          )
        end

        %{state | raw_iodata: [chunk | state.raw_iodata], raw_bytes: new_bytes}
      else
        state
      end

    state
  end

  defp finalize_stream(state), do: state
end

defmodule ReqLLM.FixtureCaptureEqualityTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import ReqLLM.Test.StreamServerHelpers

  require Logger

  alias ReqLLM.FixtureCapture
  alias ReqLLM.FixtureCaptureEqualityTest.OldCapture
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.StreamServer
  alias ReqLLM.Test.Billing.{Capture, Run}

  @moduletag :tmp_dir

  @models [
    %LLMDB.Model{provider: :test, id: "test-model"},
    %LLMDB.Model{provider: :openai, id: "gpt-4o", provider_model_id: "gpt-4o-2024-08-06"}
  ]

  @header_sets [
    plain: [{"content-type", "application/json"}],
    secrets: [
      {"Authorization", "Bearer sk-secret"},
      {"x-api-key", "secret-key"},
      {"X-Goog-Api-Key", "goog-secret"},
      {"cookie", "session=abc"},
      {"anthropic-api-key", "ant-secret"},
      {"openai-organization", "org-secret"},
      {"x-amz-security-token", "amz-secret"},
      {"user-agent", "req_llm"}
    ]
  ]

  @response_header_sets [
    plain: [{"content-type", "application/json"}],
    secrets: [
      {"content-type", "text/event-stream"},
      {"set-cookie", "a=b"},
      {"x-request-id", "req_1"},
      {"Anthropic-Organization-Id", "org"}
    ]
  ]

  @buffered_bodies [
    success: {200, %{"id" => "chatcmpl-1", "choices" => [%{"message" => %{"content" => "hi"}}]}},
    http_error: {429, %{"error" => %{"message" => "rate limited", "type" => "rate_limit"}}},
    server_error: {500, ""},
    text_body: {200, "plain text body"},
    binary_body: {200, <<0xFF, 0xFE, 0x00, 0x81, "tail">>},
    list_body: {200, [%{"a" => 1}, %{"b" => 2}]}
  ]

  @stream_chunks [
    success: [
      "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n",
      "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\n",
      "data: [DONE]\n\n"
    ],
    http_error: ["{\"error\":{\"message\":\"overloaded\",\"type\":\"overloaded_error\"}}"],
    truncated: ["data: {\"choices\":[{\"delta\":{\"content\":\"par"],
    binary: [<<0xFF, 0xFE, 0xFD>>, "data: ok\n\n", <<0x80, 0x81>>],
    with_empty: ["", "data: a\n\n", "", "data: [DONE]\n\n"]
  ]

  @stream_statuses [200, 500, nil]

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:req_llm, :debug)
    previous_level = Logger.level()
    Application.put_env(:req_llm, :debug, true)
    Logger.configure(level: :debug)

    on_exit(fn ->
      Logger.configure(level: previous_level)

      if is_nil(previous),
        do: Application.delete_env(:req_llm, :debug),
        else: Application.put_env(:req_llm, :debug, previous)
    end)

    {:ok, path: Path.join(tmp_dir, "fixture.json")}
  end

  describe "buffered capture" do
    test "old and new write equal fixture files and logs", %{path: path} do
      count =
        for model <- @models,
            {_name, headers} <- @header_sets,
            {_rname, resp_headers} <- @response_header_sets,
            {_bname, {status, body}} <- @buffered_bodies,
            canonical <- [%{"model" => "m", "messages" => []}, nil, [%{"name" => "file"}]],
            reduce: 0 do
          acc ->
            request = buffered_request(model, headers, path, canonical)

            response = %Req.Response{
              status: status,
              headers: map_headers(resp_headers),
              body: body
            }

            encode_info = %{canonical_json: canonical}

            old =
              run(path, fn -> OldCapture.save_fixture(path, encode_info, request, response) end)

            new =
              run(path, fn ->
                FixtureCapture.record(:buffered, path, encode_info, request, response)
              end)

            assert_buffered_outcome(old, headers, resp_headers)
            assert old == new
            acc + 1
        end

      assert count == 144
    end

    test "legacy streaming responses raise the same error", %{path: path} do
      [model | _] = @models
      request = buffered_request(model, [], path, %{})

      for body <- [%{"a" => 1}, Stream.map([1], & &1), fn -> :ok end] do
        response = %Req.Response{
          status: 200,
          headers: %{"content-type" => ["text/event-stream"]},
          body: body
        }

        encode_info = %{canonical_json: %{}}
        old = run(path, fn -> OldCapture.save_fixture(path, encode_info, request, response) end)

        new =
          run(path, fn ->
            FixtureCapture.record(:buffered, path, encode_info, request, response)
          end)

        assert {:raised, _, _, _} = old
        assert old == new
      end
    end

    test "undecoded event-stream body is saved as a buffered response", %{path: path} do
      [model | _] = @models
      request = %{buffered_request(model, [], path, %{}) | options: %{decode_body: false}}

      response = %Req.Response{
        status: 200,
        headers: %{"content-type" => ["text/event-stream"]},
        body: "data: x\n\n"
      }

      encode_info = %{canonical_json: %{}}
      old = run(path, fn -> OldCapture.save_fixture(path, encode_info, request, response) end)

      new =
        run(path, fn -> FixtureCapture.record(:buffered, path, encode_info, request, response) end)

      assert {:ok, :ok, _, file} = old
      assert is_binary(file)
      assert old == new
    end

    test "billing capture writes redacted files", %{path: path} do
      count =
        for model <- @models,
            {header_set, headers} <- @header_sets,
            {_bname, {status, body}} <- @buffered_bodies,
            reduce: 0 do
          acc ->
            request = buffered_request(model, headers, path, %{"model" => "m"})
            response = %Req.Response{status: status, headers: %{}, body: body}

            assert {:ok, {^request, ^response}, _log, file} =
                     run(path, fn -> FixtureCapture.record(:billing, request, response) end)

            assert is_binary(file)
            decoded = Jason.decode!(file)

            if header_set == :secrets do
              request_headers = decoded["request"]["headers"]

              for {key, secret} <- headers, key != "user-agent" do
                assert request_headers[key] == "[REDACTED:#{key}]"
                refute file =~ secret
              end

              assert request_headers["user-agent"] == ["req_llm"]
            end

            acc + 1
        end

      assert count == 24
    end

    test "billing capture redacts all sensitive headers in request_meta and written fixtures", %{
      path: path
    } do
      [model | _] = @models

      sensitive_headers = [
        {"Authorization", "Bearer sk-secret"},
        {"x-api-key", "secret-api-key"},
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

      request = buffered_request(model, sensitive_headers, path, %{"model" => "m"})
      response = %Req.Response{status: 200, headers: %{}, body: %{"ok" => true}}

      meta = FixtureCapture.request_meta(:billing, request, %{"model" => "m"})

      for {key, secret} <- sensitive_headers, key != "user-agent" do
        assert meta.headers[key] == ["[REDACTED:#{String.downcase(key)}]"]
        refute inspect(meta.headers) =~ secret
      end

      assert meta.headers["user-agent"] == ["req_llm"]

      assert {:ok, {^request, ^response}, _log, file} =
               run(path, fn -> FixtureCapture.record(:billing, request, response) end)

      decoded = Jason.decode!(file)
      request_headers = decoded["request"]["headers"]

      for {key, secret} <- sensitive_headers, key != "user-agent" do
        assert request_headers[key] == "[REDACTED:#{key}]"
        refute file =~ secret
      end

      assert request_headers["user-agent"] == ["req_llm"]
    end
  end

  describe "streamed capture" do
    test "old and new write equal fixture files, state, and logs", %{path: path} do
      count =
        for model <- @models,
            {_name, headers} <- @header_sets,
            {_rname, resp_headers} <- @response_header_sets,
            {_cname, chunks} <- @stream_chunks,
            status <- @stream_statuses,
            reduce: 0 do
          acc ->
            context = stream_context(headers, status, resp_headers)
            canonical = %{"stream" => true}

            old =
              run(path, fn ->
                state = old_stream_state(path, context, canonical, model, OldCapture)
                state = Enum.reduce(chunks, state, &OldCapture.capture_data_chunk/2)
                first = OldCapture.finalize_stream_with_fixture(state)
                second = OldCapture.finalize_stream_with_fixture(first)
                stream_summary(first, second)
              end)

            new =
              run(path, fn ->
                state =
                  old_stream_state(path, context, canonical, model, ReqLLM.Step.Fixture.Backend)

                state = Enum.reduce(chunks, state, &new_capture/2)
                first = new_finalize(state)
                second = new_finalize(first)
                stream_summary(first, second)
              end)

            assert {:ok, {%{fixture_saved?: true}, true}, log, file} = old
            assert log =~ "Fixture marked as saved"
            assert is_binary(file)
            assert old == new
            acc + 1
        end

      assert count == 120
    end

    test "non-binary and empty chunk lists match", %{path: path} do
      [model | _] = @models
      context = stream_context(@header_sets[:secrets], 200, [])

      for chunks <- [[], [%{"not" => "binary"}, "data: x\n\n"], [{:tuple, 1}]] do
        old =
          run(path, fn ->
            OldCapture.save_streaming_fixture(context, path, %{}, model, chunks)
          end)

        new =
          run(path, fn ->
            ReqLLM.Step.Fixture.Backend.save_streaming_fixture(context, path, %{}, model, chunks)
          end)

        assert old == new
      end

      assert OldCapture.save_streaming_fixture(context, nil, %{}, model, ["x"]) ==
               ReqLLM.Step.Fixture.Backend.save_streaming_fixture(context, nil, %{}, model, ["x"])
    end

    test "cancelled stream captures chunks and saves nothing", %{path: path} do
      [model | _] = @models
      context = stream_context(@header_sets[:secrets], 200, [])
      chunks = ["data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n", <<0xFF>>]

      old_state =
        Enum.reduce(
          chunks,
          old_stream_state(path, context, %{}, model, OldCapture),
          &OldCapture.capture_data_chunk/2
        )

      new_state =
        Enum.reduce(
          chunks,
          old_stream_state(path, context, %{}, model, ReqLLM.Step.Fixture.Backend),
          &new_capture/2
        )

      assert Map.take(old_state, [:raw_iodata, :raw_bytes]) ==
               Map.take(new_state, [:raw_iodata, :raw_bytes])

      server =
        start_server(
          model: model,
          fixture_path: path,
          fixture_backend: ReqLLM.Step.Fixture.Backend
        )

      :ok = StreamServer.set_fixture_context(server, context, %{})
      Enum.each(chunks, &StreamServer.http_event(server, {:data, &1}))
      :ok = StreamServer.cancel(server)

      refute File.exists?(path)
    end

    test "the 100MB warning and capture gate match", %{path: path} do
      [model | _] = @models
      context = stream_context([], 200, [])

      for {fixture_path, raw_bytes, chunk} <- [
            {path, 99_999_999, "abc"},
            {path, 100_000_001, "abc"},
            {path, 0, "abc"},
            {nil, 0, "abc"},
            {path, 0, {:not, :binary}}
          ] do
        base = %{
          old_stream_state(fixture_path, context, %{}, model, OldCapture)
          | raw_bytes: raw_bytes
        }

        old =
          run(path, fn ->
            Map.take(OldCapture.capture_data_chunk(chunk, base), [:raw_iodata, :raw_bytes])
          end)

        new = run(path, fn -> Map.take(new_capture(chunk, base), [:raw_iodata, :raw_bytes]) end)

        assert old == new
      end
    end

    test "StreamServer writes the file the old capture writes", %{path: path} do
      count =
        for model <- @models,
            {_name, headers} <- @header_sets,
            {_cname, chunks} <- @stream_chunks,
            ending <- [:done, :exit],
            reduce: 0 do
          acc ->
            context = HTTPContext.new("https://api.example.test/v1/chat", :post, Map.new(headers))
            resp_headers = [{"content-type", "text/event-stream"}, {"set-cookie", "s=1"}]
            canonical = %{"stream" => true, "model" => model.id}

            old =
              run(path, fn ->
                updated = HTTPContext.update_response(context, 200, Map.new(resp_headers))
                state = old_stream_state(path, updated, canonical, model, OldCapture)
                state = Enum.reduce(chunks, state, &OldCapture.capture_data_chunk/2)
                OldCapture.finalize_stream_with_fixture(state).fixture_saved?
              end)

            new =
              run(path, fn ->
                server =
                  start_server(
                    model: model,
                    fixture_path: path,
                    fixture_backend: ReqLLM.Step.Fixture.Backend
                  )

                :ok = StreamServer.set_fixture_context(server, context, canonical)
                StreamServer.http_event(server, {:status, 200})
                StreamServer.http_event(server, {:headers, resp_headers})
                Enum.each(chunks, &StreamServer.http_event(server, {:data, &1}))
                finish_server(server, ending)
                true
              end)

            assert strip_logs(old) == strip_logs(new)
            acc + 1
        end

      assert count == 40
    end

    test "StreamServer does not save a stream that fails with an HTTP status", %{path: path} do
      [model | _] = @models
      context = stream_context(@header_sets[:secrets], nil, [])

      server =
        start_server(
          model: model,
          fixture_path: path,
          fixture_backend: ReqLLM.Step.Fixture.Backend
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
      context = stream_context(@header_sets[:plain], 200, [])
      finch_request = Finch.build(:post, "https://api.example.test/v1/responses", [], "{}")

      nil_observer = FixtureCapture.stream_observer(nil, context, finch_request)
      assert :ok == nil_observer.(:request)
      assert :ok == nil_observer.({:data, "chunk"})

      missing_observer =
        FixtureCapture.stream_observer(
          path,
          context,
          finch_request,
          ReqLLM.FixtureCaptureEqualityTest.MissingBackend
        )

      assert :ok == missing_observer.(:request)
      assert :ok == missing_observer.(:done)
    end

    test "dispatches stream events through ReqLLM.Step.Fixture.Backend", %{tmp_dir: tmp_dir} do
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
    test "redacts all 14 sensitive headers before appending to raw.jsonl", %{tmp_dir: tmp_dir} do
      dir = Path.join(tmp_dir, "billing_buffered_started")
      Run.create!(dir, [], budget_micros: 1_000, max_requests: 5)
      attempt = Run.reserve!(dir, %{case_id: "buffered_started_redaction"}, 100)
      fixture_path = Path.join([dir, "transcripts", "#{attempt["fixture"]}.json"])
      [model | _] = @models

      sensitive_headers = [
        {"Authorization", "Bearer sk-live-auth-secret"},
        {"x-api-key", "live-secret-x-api-key"},
        {"X-Goog-Api-Key", "live-secret-goog-key"},
        {"x-amz-security-token", "live-secret-amz-token"},
        {"anthropic-api-key", "live-secret-anthropic-key"},
        {"openai-api-key", "live-secret-openai-key"},
        {"x-auth-token", "live-secret-auth-token"},
        {"bearer", "live-secret-bearer-token"},
        {"api-key", "live-secret-generic-api-key"},
        {"access-token", "live-secret-access-token"},
        {"cookie", "session=live-secret-cookie"},
        {"set-cookie", "session=live-secret-set-cookie"},
        {"anthropic-organization-id", "live-secret-anthropic-org"},
        {"openai-organization", "live-secret-openai-org"},
        {"user-agent", "req_llm"}
      ]

      request = buffered_request(model, sensitive_headers, fixture_path, %{"model" => "m"})

      with_billing_run_env(dir, fn ->
        assert :ok == Capture.buffered_started(fixture_path, request)
      end)

      raw_text = File.read!(Path.join(dir, "raw.jsonl"))
      assert [record] = Run.records(dir, "raw.jsonl")
      assert record["kind"] == "request_started"
      assert record["headers"]["user-agent"] == ["req_llm"]

      for {key, secret} <- sensitive_headers, key != "user-agent" do
        refute raw_text =~ secret

        assert record["headers"][key] in [
                 "[REDACTED]",
                 ["[REDACTED:#{String.downcase(key)}]"]
               ]
      end
    end
  end

  defp assert_buffered_outcome(result, headers, resp_headers) do
    if {"content-type", "text/event-stream"} in resp_headers do
      assert {:raised, RuntimeError, "Legacy streaming path detected" <> _, _log} = result
    else
      assert {:ok, :ok, log, file} = result
      assert log =~ "[Fixture] Saved successfully (non-streaming)"

      if {"x-api-key", "secret-key"} in headers do
        assert file =~ "[REDACTED:x-api-key]"
        refute file =~ "secret-key"
      end
    end
  end

  defp finish_server(server, :done) do
    StreamServer.http_event(server, :done)
    {:ok, _metadata} = StreamServer.await_metadata(server, 1_000)
  end

  defp finish_server(server, :exit) do
    task = Task.async(fn -> receive(do: (:go -> :ok)) end)
    StreamServer.attach_http_task(server, task.pid)
    send(task.pid, :go)
    Task.await(task)
    {:ok, _metadata} = StreamServer.await_metadata(server, 1_000)
  end

  defp new_capture(chunk, state) do
    {raw_iodata, raw_bytes} =
      FixtureCapture.capture_chunk(state.fixture_path, state.raw_iodata, state.raw_bytes, chunk)

    %{state | raw_iodata: raw_iodata, raw_bytes: raw_bytes}
  end

  defp new_finalize(state) do
    fixture_saved? =
      state
      |> Map.take([
        :fixture_path,
        :fixture_backend,
        :http_context,
        :canonical_json,
        :model,
        :raw_iodata,
        :raw_bytes,
        :fixture_saved?
      ])
      |> FixtureCapture.save_stream()

    %{state | fixture_saved?: fixture_saved?}
  end

  defp stream_summary(first, second) do
    {Map.take(first, [:raw_iodata, :raw_bytes, :fixture_saved?]), second.fixture_saved?}
  end

  defp old_stream_state(path, context, canonical, model, backend) do
    %{
      fixture_path: path,
      fixture_backend: backend,
      http_context: context,
      canonical_json: canonical,
      model: model,
      raw_iodata: [],
      raw_bytes: 0,
      fixture_saved?: false
    }
  end

  defp stream_context(headers, status, resp_headers) do
    context = HTTPContext.new("https://api.example.test:8443/v1/stream", :post, Map.new(headers))

    case status do
      nil -> context
      status -> HTTPContext.update_response(context, status, Map.new(resp_headers))
    end
  end

  defp buffered_request(model, headers, path, canonical) do
    %Req.Request{
      method: :post,
      url: URI.parse("https://api.example.test/v1/chat/completions?x=1"),
      headers: map_headers(headers),
      options: %{},
      private: %{
        req_llm_model: model,
        llm_fixture_path: path,
        llm_canonical_json: canonical
      }
    }
  end

  defp map_headers(headers), do: Map.new(headers, fn {k, v} -> {k, [v]} end)

  defp run(path, fun) do
    File.rm(path)

    {result, log} =
      with_log([level: :debug], fn ->
        try do
          {:ok, fun.()}
        rescue
          error -> {:raised, error.__struct__, Exception.message(error)}
        end
      end)

    file = if File.exists?(path), do: normalize_file(File.read!(path))
    File.rm(path)

    case result do
      {:ok, value} -> {:ok, value, normalize_log(log), file}
      {:raised, module, message} -> {:raised, module, message, normalize_log(log)}
    end
  end

  defp strip_logs({:ok, _value, _log, file}), do: file
  defp strip_logs(other), do: other

  defp normalize_file(content) do
    String.replace(content, ~r/"captured_at": "[^"]*"/, ~s("captured_at": "<time>"))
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

  defp normalize_log(log) do
    log
    |> String.replace(~r/\d{2}:\d{2}:\d{2}\.\d{3} /, "")
    |> String.replace(~r/#PID<[\d.]+>/, "#PID<>")
    |> String.replace(~r/#Reference<[\d.]+>/, "#Reference<>")
  end
end

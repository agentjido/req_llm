defmodule ReqLLM.FixtureCapture do
  @moduledoc false

  import ReqLLM.Debug, only: [dbug: 2]

  require Logger
  require ReqLLM.Debug, as: Debug

  @vcr ReqLLM.Test.VCR
  @chunk_collector ReqLLM.Test.ChunkCollector
  @fixture_backend ReqLLM.Step.Fixture.Backend

  @sensitive_keys [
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

  @type stream_facts :: %{
          required(:fixture_path) => Path.t() | nil,
          required(:fixture_backend) => module(),
          required(:http_context) => term(),
          required(:canonical_json) => term(),
          required(:model) => term(),
          required(:raw_iodata) => list(),
          required(:raw_bytes) => non_neg_integer(),
          required(:fixture_saved?) => boolean()
        }

  @doc false
  @spec stream_observer(Path.t() | nil, term(), Finch.Request.t(), module()) :: (term() -> term())
  def stream_observer(path, context, request, backend \\ @fixture_backend)
  def stream_observer(nil, _context, _request, _backend), do: fn _event -> :ok end

  def stream_observer(path, context, request, backend) do
    case Code.ensure_loaded(backend) do
      {:module, loaded} ->
        if function_exported?(loaded, :observe_stream_event, 4) do
          body = ReqLLM.Streaming.Fixtures.canonical_json_from_finch_request(request)

          fn event ->
            Function.capture(loaded, :observe_stream_event, 4).(path, context, body, event)
          end
        else
          fn _event -> :ok end
        end

      {:error, _} ->
        fn _event -> :ok end
    end
  end

  @doc false
  @spec capture_chunk(Path.t() | nil, list(), non_neg_integer(), term()) ::
          {list(), non_neg_integer()}
  def capture_chunk(fixture_path, raw_iodata, raw_bytes, chunk) do
    if fixture_path && is_binary(chunk) do
      new_bytes = raw_bytes + byte_size(chunk)

      if new_bytes > 100_000_000 and raw_bytes <= 100_000_000 do
        Logger.warning(
          "Streaming fixture exceeded 100MB at #{fixture_path} - consider reviewing test data size"
        )
      end

      {[chunk | raw_iodata], new_bytes}
    else
      {raw_iodata, raw_bytes}
    end
  end

  @doc false
  @spec save_stream(stream_facts()) :: boolean()
  def save_stream(facts) do
    Debug.dbug(
      fn ->
        "finalize_stream_with_fixture: fixture_path=#{inspect(facts.fixture_path)}, has_http_context=#{inspect(facts.http_context != nil)}, has_canonical_json=#{inspect(facts.canonical_json != nil)}, already_saved=#{facts.fixture_saved?}"
      end,
      component: :stream_server
    )

    if facts.fixture_path && facts.http_context && facts.canonical_json && !facts.fixture_saved? do
      Debug.dbug(
        fn ->
          "Attempting to save streaming fixture to #{Path.relative_to_cwd(facts.fixture_path)}"
        end,
        component: :stream_server
      )

      try do
        fixture_backend = facts.fixture_backend

        case Code.ensure_loaded(fixture_backend) do
          {:module, ^fixture_backend} ->
            Debug.dbug(
              fn -> "Calling save_streaming_fixture with #{facts.raw_bytes} bytes..." end,
              component: :stream_server
            )

            iodata = Enum.reverse(facts.raw_iodata)

            fixture_backend.save_streaming_fixture(
              facts.http_context,
              facts.fixture_path,
              facts.canonical_json,
              facts.model,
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

      Debug.dbug("Fixture marked as saved", component: :stream_server)
      true
    else
      Debug.dbug("Skipping fixture save - missing requirements or already saved",
        component: :stream_server
      )

      facts.fixture_saved?
    end
  end

  @doc false
  @spec record(:buffered, Path.t(), map(), Req.Request.t(), Req.Response.t()) :: :ok | no_return()
  def record(:buffered, path, encode_info, %Req.Request{} = req, %Req.Response{} = resp) do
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

    request_meta = request_meta(:buffered, req, encode_info.canonical_json)
    response_meta = response_meta(:buffered, resp)

    Logger.debug("Fixture request: method=#{request_meta.method}, url=#{request_meta.url}")
    Logger.debug("Fixture response: status=#{response_meta.status}")

    body = Jason.encode!(encode_body(resp.body))
    body_size = byte_size(body)

    Logger.debug("Fixture recording non-streaming response, body_size=#{body_size}")

    result =
      try do
        vcr_record(path,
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

  @doc false
  @spec record(
          :stream,
          Path.t(),
          map(),
          ReqLLM.Streaming.Fixtures.HTTPContext.t(),
          term(),
          list()
        ) ::
          :ok | no_return()
  def record(
        :stream,
        path,
        encode_info,
        %ReqLLM.Streaming.Fixtures.HTTPContext{} = http_context,
        model,
        chunks
      )
      when is_list(chunks) do
    model_spec = "#{model.provider}:#{model.provider_model_id || model.id}"

    request_meta = request_meta(:stream, http_context, encode_info.canonical_json)
    response_meta = response_meta(:stream, http_context)

    if chunks in [nil, []] do
      raise "Fixture save failed for #{Path.relative_to_cwd(path)}: no chunks provided"
    else
      chunk_collector = test_module(@chunk_collector)
      {:ok, collector} = Function.capture(chunk_collector, :start_link, 0).()
      add_chunk = Function.capture(chunk_collector, :add_chunk, 2)

      Enum.each(chunks, fn chunk ->
        binary = if is_binary(chunk), do: chunk, else: inspect(chunk)
        add_chunk.(collector, binary)
      end)

      case vcr_record(path,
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

  @doc false
  @spec record(:billing, Req.Request.t(), Req.Response.t()) :: {Req.Request.t(), Req.Response.t()}
  @spec record(:websocket, Path.t(), list()) :: :ok
  def record(:billing, request, response) do
    path = request.private[:llm_fixture_path]

    if path && not File.exists?(path) do
      model = request.private[:req_llm_model]
      raw = if is_binary(response.body), do: response.body, else: Jason.encode!(response.body)

      :ok =
        vcr_record(path,
          provider: model.provider,
          model: "#{model.provider}:#{model.provider_model_id || model.id}",
          request: request_meta(:billing, request, request.private[:llm_canonical_json] || %{}),
          response: response_meta(:billing, response),
          body: raw
        )
    end

    {request, response}
  end

  def record(:websocket, path, frames) when is_binary(path) and is_list(frames) do
    File.mkdir_p!(Path.dirname(path))

    fixture = %{
      "format" => "responses_websocket_v1",
      "request" => %{"url" => "wss://api.openai.com/v1/responses"},
      "frames" => frames
    }

    File.write!(path, Jason.encode!(fixture, pretty: true) <> "\n")
  end

  @doc false
  @spec request_meta(:buffered | :stream | :billing, term(), term()) :: map()
  def request_meta(:buffered, %Req.Request{} = req, canonical_json) do
    %{
      method: to_string(req.method),
      url: URI.to_string(req.url),
      headers: mapify_headers(req.headers),
      canonical_json: canonical_json
    }
  end

  def request_meta(:stream, http_context, canonical_json) do
    %{
      method: String.upcase(to_string(http_context.method)),
      url: http_context.url,
      headers: http_context.req_headers || %{},
      canonical_json: canonical_json
    }
  end

  def request_meta(:billing, %Req.Request{} = request, canonical_json) do
    %{
      method: to_string(request.method),
      url: URI.to_string(request.url),
      headers: mapify_headers(request.headers),
      canonical_json: canonical_json
    }
  end

  @doc false
  @spec response_meta(:buffered | :stream | :billing, term()) :: map()
  def response_meta(:buffered, %Req.Response{} = resp) do
    %{
      status: resp.status,
      headers: resp.headers |> Enum.to_list()
    }
  end

  def response_meta(:stream, http_context) do
    headers =
      case http_context.resp_headers do
        h when is_map(h) -> Enum.to_list(h)
        h when is_list(h) -> h
        _ -> []
      end

    %{
      status: http_context.status || 200,
      headers: headers
    }
  end

  def response_meta(:billing, %Req.Response{} = response) do
    %{status: response.status, headers: Enum.to_list(response.headers)}
  end

  @doc false
  @spec sanitize_headers(map()) :: map()
  def sanitize_headers(headers) do
    Enum.reduce(headers, %{}, fn {key, value}, acc ->
      normalized_key = String.downcase(to_string(key))

      sanitized_value =
        if normalized_key in @sensitive_keys, do: ["[REDACTED:#{normalized_key}]"], else: value

      Map.put(acc, key, sanitized_value)
    end)
  end

  defp vcr_record(path, opts), do: Function.capture(test_module(@vcr), :record, 2).(path, opts)

  defp test_module(module) do
    {:module, loaded} = Code.ensure_loaded(module)
    loaded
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

  defp mapify_headers(headers) do
    headers
    |> Map.new(fn {k, v} -> {k, v} end)
    |> sanitize_headers()
  end

  defp encode_body(bin) when is_binary(bin), do: %{"b64" => Base.encode64(bin)}
  defp encode_body(other), do: other
end

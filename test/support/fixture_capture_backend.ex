defmodule ReqLLM.Test.FixtureCaptureBackend do
  @moduledoc """
  Test-only fixture capture, VCR replay, request-diff verification, and billing capture backend
  for `ReqLLM.FixtureCapture`.
  """

  import ReqLLM.Debug, only: [dbug: 2]

  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Provider.Utils
  alias ReqLLM.ProviderDispatch
  alias ReqLLM.Streaming.Fixtures, as: StreamingFixtures
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.Test.Billing.Capture, as: BillingCapture
  alias ReqLLM.Test.ChunkCollector
  alias ReqLLM.Test.FixturePath
  alias ReqLLM.Test.Fixtures
  alias ReqLLM.Test.VCR

  require Logger
  require ReqLLM.Debug, as: Debug

  @spec attach_fixture(Request.t(), LLMDB.Model.t(), keyword()) :: Request.t()
  def attach_fixture(%Request{} = request, %LLMDB.Model{} = model, opts \\ []) do
    fallback_fixture = request.options[:fixture] || request.private[:fixture]
    fixture_opt = Keyword.get(opts, :fixture, fallback_fixture)

    case normalize_fixture_tuple(model, fixture_opt) do
      {:ok, {_provider, name} = fixture_tuple} ->
        validate_fixture_name!(name)

        request
        |> Request.put_private(:req_llm_model, model)
        |> Request.put_private(:fixture, fixture_tuple)
        |> ensure_canonical_json()

      :error ->
        request
    end
  end

  @spec maybe_replay_buffered(Request.t(), keyword()) ::
          {:replay, Request.t(), Response.t()} | {:live, Request.t()} | :no_fixture
  def maybe_replay_buffered(%Request{} = request, opts \\ []) do
    model = resolve_request_model(request, opts)
    fallback_fixture = request.private[:fixture] || request.options[:fixture]
    fixture_opt = Keyword.get(opts, :fixture, fallback_fixture)

    with %LLMDB.Model{} <- model,
         {:ok, {_provider, name} = fixture_tuple} <-
           normalize_fixture_tuple(model, fixture_opt) do
      validate_fixture_name!(name)
      mode = Fixtures.mode()
      path = resolve_fixture_path(model, name, mode)

      prepared =
        request
        |> Request.put_private(:req_llm_model, model)
        |> Request.put_private(:fixture, fixture_tuple)
        |> Request.put_private(:llm_fixture_path, path)
        |> Request.put_private(:llm_fixture_name, name)
        |> Request.put_private(:llm_fixture_model, model)
        |> ensure_canonical_json()

      if mode == :record do
        BillingCapture.buffered_started(path, prepared)
        {:live, prepared}
      else
        response = load_buffered_replay!(path, prepared)
        {:replay, Request.put_private(prepared, :llm_fixture_replay, true), response}
      end
    else
      _other -> :no_fixture
    end
  end

  @spec maybe_record_buffered(Request.t(), Response.t()) :: :ok
  def maybe_record_buffered(%Request{} = request, %Response{} = response) do
    path = request.private[:llm_fixture_path]

    cond do
      is_nil(path) or request.private[:llm_fixture_replay] == true ->
        :ok

      billing_run?() ->
        _ = BillingCapture.buffered_response({request, response})
        :ok

      true ->
        encode_info = %{canonical_json: capture_canonical_json(request)}
        record(:buffered, path, encode_info, request, response)
    end
  end

  @spec maybe_fallback_credential_error(Request.t(), term()) ::
          {:replay, Response.t()} | :no_fallback
  def maybe_fallback_credential_error(%Request{} = request, exception) do
    path = request.private[:llm_fixture_path]
    model = request.private[:req_llm_model] || request.private[:model]

    with true <- credential_fallback_allowed?(),
         true <- is_binary(path) and File.exists?(path),
         %LLMDB.Model{} <- model,
         true <- provider_credential_missing?(model, request, exception) do
      Logger.warning(
        "Credentials missing for #{model.provider}:#{model.provider_model_id || model.id} " <>
          "during fixture recording; falling back to #{Path.relative_to_cwd(path)}"
      )

      {:replay, load_buffered_replay!(path, request)}
    else
      _other -> :no_fallback
    end
  end

  @spec capture_canonical_json(Request.t()) :: term()
  def capture_canonical_json(%Request{private: %{llm_canonical_json: json}})
      when not is_nil(json) do
    json
  end

  def capture_canonical_json(%Request{options: %{form_multipart: parts}}) when is_list(parts) do
    Enum.map(parts, &summarize_multipart_part/1)
  end

  def capture_canonical_json(%Request{options: %{json: json_map}}) when not is_nil(json_map) do
    json_map
  end

  def capture_canonical_json(%Request{body: {:json, json_map}}), do: json_map

  def capture_canonical_json(%Request{body: body, headers: headers}) when is_binary(body) do
    decode_request_body(body, headers)
  end

  def capture_canonical_json(%Request{body: body, headers: headers}) when is_list(body) do
    body
    |> IO.iodata_to_binary()
    |> decode_request_body(headers)
  end

  def capture_canonical_json(%Request{body: body}), do: body

  @spec save_streaming_fixture(HTTPContext.t(), Path.t() | nil, term(), term(), list()) :: :ok
  def save_streaming_fixture(%HTTPContext{} = ctx, path, canonical_json, model, chunks) do
    if path do
      record(:stream, path, %{canonical_json: canonical_json}, ctx, model, chunks)
    else
      :ok
    end
  end

  @spec observe_stream_event(Path.t(), term(), term(), term()) :: term()
  def observe_stream_event(path, context, request_body, event) do
    BillingCapture.observe_stream(path, context, request_body, event)
  end

  @spec stream_observer(Path.t() | nil, term(), Finch.Request.t() | Request.t(), module()) ::
          (term() -> term())
  def stream_observer(path, context, request, target \\ FixtureCapture)
  def stream_observer(nil, _context, _request, _target), do: fn _event -> :ok end

  def stream_observer(path, context, request, target) do
    case load_optional_module(target) do
      {:ok, loaded} ->
        if function_exported?(loaded, :observe_stream_event, 4) do
          body = extract_stream_canonical_json(request)
          fn event -> loaded.observe_stream_event(path, context, body, event) end
        else
          fn _event -> :ok end
        end

      :error ->
        fn _event -> :ok end
    end
  end

  @spec capture_chunk(Path.t() | nil, list(), non_neg_integer(), term()) ::
          {list(), non_neg_integer()}
  def capture_chunk(fixture_path, raw_iodata, raw_bytes, chunk) do
    if fixture_path && is_binary(chunk) do
      new_bytes = raw_bytes + byte_size(chunk)

      if new_bytes > 100_000_000 and raw_bytes <= 100_000_000 do
        Logger.warning(
          "Streaming fixture exceeded 100MB at #{fixture_path} - " <>
            "consider reviewing test data size"
        )
      end

      {[chunk | raw_iodata], new_bytes}
    else
      {raw_iodata, raw_bytes}
    end
  end

  @spec save_stream(FixtureCapture.stream_facts()) :: boolean()
  def save_stream(facts) do
    Debug.dbug(
      fn ->
        "finalize_stream_with_fixture: fixture_path=#{inspect(facts.fixture_path)}, " <>
          "has_http_context=#{inspect(facts.http_context != nil)}, " <>
          "has_canonical_json=#{inspect(facts.canonical_json != nil)}, " <>
          "already_saved=#{facts.fixture_saved?}"
      end,
      component: :stream_server
    )

    if saveable_stream?(facts) do
      dispatch_save_stream(facts)
      Debug.dbug("Fixture marked as saved", component: :stream_server)
      true
    else
      Debug.dbug("Skipping fixture save - missing requirements or already saved",
        component: :stream_server
      )

      facts.fixture_saved?
    end
  end

  @spec record(:buffered, Path.t(), map(), Request.t(), Response.t()) :: :ok | no_return()
  def record(:buffered, path, encode_info, %Request{} = req, %Response{} = resp) do
    dbug(fn -> "[Fixture] Saving to #{Path.relative_to_cwd(path)}" end, component: :fixtures)
    Logger.debug("Fixture saving: path=#{Path.relative_to_cwd(path)}")

    model = req.private[:req_llm_model] || req.private[:model]
    model_spec = "#{model.provider}:#{model.provider_model_id || model.id}"

    dbug(fn -> "[Fixture] Model: #{model_spec}" end, component: :fixtures)
    Logger.debug("Fixture model_spec: #{model_spec}")

    request_meta = request_meta(:buffered, req, encode_info.canonical_json)
    response_meta = response_meta(:buffered, resp)

    Logger.debug("Fixture request: method=#{request_meta.method}, url=#{request_meta.url}")
    Logger.debug("Fixture response: status=#{response_meta.status}")

    body = Jason.encode!(encode_body(resp.body))
    Logger.debug("Fixture recording non-streaming response, body_size=#{byte_size(body)}")

    result =
      invoke_vcr_record!(
        path,
        model.provider,
        model_spec,
        request_meta,
        response_meta,
        body
      )

    case result do
      :ok ->
        dbug(
          fn ->
            "[Fixture] Saved successfully (non-streaming) -> #{Path.relative_to_cwd(path)}"
          end,
          component: :fixtures
        )

        Logger.debug("Fixture saved successfully -> #{Path.relative_to_cwd(path)}")
        :ok

      {:error, reason} ->
        dbug(
          fn -> "[Fixture] ERROR saving (non-streaming): #{inspect(reason)}" end,
          component: :fixtures
        )

        log_vcr_error(reason)
        raise "Fixture save failed for #{Path.relative_to_cwd(path)}: #{inspect(reason)}"
    end
  end

  @spec record(:stream, Path.t(), map(), HTTPContext.t(), term(), list()) :: :ok | no_return()
  def record(:stream, path, encode_info, %HTTPContext{} = http_context, model, chunks)
      when is_list(chunks) do
    model_spec = "#{model.provider}:#{model.provider_model_id || model.id}"
    request_meta = request_meta(:stream, http_context, encode_info.canonical_json)
    response_meta = response_meta(:stream, http_context)

    if chunks == [] do
      raise "Fixture save failed for #{Path.relative_to_cwd(path)}: no chunks provided"
    else
      collector = collect_stream_chunks(chunks)

      case VCR.record(path,
             provider: model.provider,
             model: model_spec,
             request: request_meta,
             response: response_meta,
             collector: collector
           ) do
        :ok ->
          dbug(
            fn -> "[Fixture] Saved successfully (streaming) -> #{Path.relative_to_cwd(path)}" end,
            component: :fixtures
          )

          Logger.debug("Saved Transcript fixture (chunks) -> #{Path.relative_to_cwd(path)}")
          :ok

        {:error, reason} ->
          dbug(fn -> "[Fixture] ERROR saving: #{inspect(reason)}" end, component: :fixtures)
          Logger.error("Fixture save failed: #{inspect(reason)}")
          raise "Fixture save failed for #{Path.relative_to_cwd(path)}: #{inspect(reason)}"
      end
    end
  end

  @spec record(:billing, Request.t(), Response.t()) :: {Request.t(), Response.t()}
  @spec record(:websocket, Path.t(), list()) :: :ok
  def record(:billing, %Request{} = request, %Response{} = response) do
    path = request.private[:llm_fixture_path]

    if path && not File.exists?(path) do
      model = request.private[:req_llm_model] || request.private[:model]
      raw = response_raw_wire_body(response)
      canonical_json = capture_canonical_json(request)

      :ok =
        VCR.record(path,
          provider: model.provider,
          model: "#{model.provider}:#{model.provider_model_id || model.id}",
          request: request_meta(:billing, request, canonical_json || %{}),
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

  @spec request_meta(:buffered | :stream | :billing, term(), term()) :: map()
  def request_meta(:buffered, %Request{} = req, canonical_json) do
    %{
      method: to_string(req.method),
      url: Request.build_url(req),
      headers: FixtureCapture.redact_headers(req.headers),
      canonical_json: canonical_json
    }
  end

  def request_meta(:stream, http_context, canonical_json) do
    %{
      method: String.upcase(to_string(http_context.method)),
      url: http_context.url,
      headers: FixtureCapture.redact_headers(http_context.req_headers || %{}),
      canonical_json: canonical_json
    }
  end

  def request_meta(:billing, %Request{} = request, canonical_json) do
    %{
      method: to_string(request.method),
      url: Request.build_url(request),
      headers: FixtureCapture.redact_headers(request.headers),
      canonical_json: canonical_json
    }
  end

  @spec response_meta(:buffered | :stream | :billing, term()) :: map()
  def response_meta(:buffered, %Response{} = resp) do
    %{
      status: resp.status,
      headers: Enum.to_list(resp.headers)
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

  def response_meta(:billing, %Response{} = response) do
    %{status: response.status, headers: Enum.to_list(response.headers)}
  end

  @spec verify_replay_request!(map(), Request.t(), Path.t()) :: :ok
  def verify_replay_request!(transcript, %Request{} = request, path) do
    recorded = comparable_recorded_request(transcript.request, transcript.provider)
    current = comparable_current_request(request, transcript.provider)

    case first_difference(recorded, current, "$") do
      nil ->
        :ok

      {field, recorded_value, current_value} ->
        raise """
        Fixture request mismatch: #{Path.relative_to_cwd(path)}
        Field: #{field}
        Recorded: #{format_difference_value(recorded_value)}
        Current: #{format_difference_value(current_value)}
        Record the fixture again only when this request change is expected.
        """
    end
  end

  defp saveable_stream?(%{fixture_saved?: saved?} = facts) do
    not saved? and truthy?(facts.fixture_path) and truthy?(facts.http_context) and
      truthy?(facts.canonical_json)
  end

  defp truthy?(value), do: value not in [nil, false]

  defp dispatch_save_stream(facts) do
    fixture_backend = Map.get(facts, :fixture_backend, FixtureCapture)

    case load_optional_module(fixture_backend) do
      {:ok, loaded} ->
        iodata = Enum.reverse(facts.raw_iodata)

        loaded.save_streaming_fixture(
          facts.http_context,
          facts.fixture_path,
          facts.canonical_json,
          facts.model,
          iodata
        )

      :error ->
        :ok
    end
  rescue
    error ->
      Logger.warning("Failed to save streaming fixture: #{inspect(error)}")
      reraise error, __STACKTRACE__
  end

  defp invoke_vcr_record!(path, provider, model_spec, request_meta, response_meta, body) do
    VCR.record(path,
      provider: provider,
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

  defp log_vcr_error(%FunctionClauseError{} = e) do
    Logger.error("FunctionClauseError in VCR.record: #{Exception.message(e)}")
    Logger.error("Module: #{e.module}, Function: #{e.function}, Arity: #{e.arity}")
  end

  defp log_vcr_error(reason) do
    Logger.error("Fixture save failed: #{inspect(reason)}")
  end

  defp collect_stream_chunks(chunks) do
    {:ok, collector} = ChunkCollector.start_link()

    Enum.each(chunks, fn chunk ->
      binary = if is_binary(chunk), do: chunk, else: inspect(chunk)
      ChunkCollector.add_chunk(collector, binary)
    end)

    collector
  end

  defp extract_stream_canonical_json(%Finch.Request{} = request) do
    StreamingFixtures.canonical_json_from_finch_request(request)
  end

  defp extract_stream_canonical_json(%Request{} = request) do
    capture_canonical_json(request)
  end

  defp extract_stream_canonical_json(_other), do: %{}

  defp resolve_request_model(%Request{private: private, options: options}, opts) do
    Keyword.get(opts, :model) ||
      private[:req_llm_model] ||
      private[:model] ||
      options[:model]
  end

  defp normalize_fixture_tuple(_model, nil), do: :error

  defp normalize_fixture_tuple(_model, {provider, name})
       when is_atom(provider) and is_binary(name) do
    {:ok, {provider, name}}
  end

  defp normalize_fixture_tuple(%LLMDB.Model{provider: provider}, name) when is_binary(name) do
    {:ok, {provider, name}}
  end

  defp normalize_fixture_tuple(_model, _other), do: :error

  defp validate_fixture_name!(fixture_name) do
    if Path.basename(fixture_name) != fixture_name do
      raise ArgumentError,
            "fixture name cannot contain path separators: #{inspect(fixture_name)}"
    end

    :ok
  end

  defp ensure_canonical_json(%Request{private: private} = request) do
    if Map.has_key?(private, :llm_canonical_json) do
      request
    else
      Request.put_private(request, :llm_canonical_json, capture_canonical_json(request))
    end
  end

  defp resolve_fixture_path(model, fixture_name, :record) do
    case Fixtures.capture_path(model, fixture: fixture_name) do
      path when is_binary(path) -> path
      _other -> FixturePath.file(model, fixture_name)
    end
  end

  defp resolve_fixture_path(model, fixture_name, _mode) do
    Fixtures.replay_file(model, fixture_name)
  end

  defp load_buffered_replay!(path, %Request{} = request) do
    if not File.exists?(path) do
      raise """
      Fixture not found: #{path}
      Run the test once with REQ_LLM_FIXTURES_MODE=record to capture it.
      """
    end

    case VCR.load(path) do
      {:ok, transcript} ->
        verify_replay_request!(transcript, request, path)
        status = VCR.status(transcript)
        headers = VCR.headers(transcript)
        raw_body = VCR.replay_body(transcript)

        decoded_body =
          if skip_body_decode?(request) do
            raw_body
          else
            VCR.replay_response_body(transcript)
          end

        Response.new(
          status: status,
          headers: headers,
          body: decoded_body,
          raw_body: raw_body
        )

      {:error, _reason} ->
        raise """
        Failed to load Transcript fixture: #{path}
        Delete and regenerate with REQ_LLM_FIXTURES_MODE=record.
        """
    end
  end

  defp skip_body_decode?(%Request{options: options}) do
    Map.get(options, :decode_body) == false or Map.get(options, :raw) == true
  end

  defp comparable_recorded_request(request, provider) do
    %{
      "method" => normalize_method(request_value(request, :method)),
      "url" => normalize_url(request_value(request, :url), provider),
      "canonical_json" =>
        request
        |> request_value(:canonical_json)
        |> unwrap_legacy_canonical_json()
        |> normalize_json()
    }
  end

  defp comparable_current_request(%Request{} = request, provider) do
    %{
      "method" => normalize_method(request.method),
      "url" => normalize_url(Request.build_url(request), provider),
      "canonical_json" => normalize_json(capture_canonical_json(request))
    }
  end

  defp normalize_method(method), do: method |> to_string() |> String.downcase()

  defp request_value(request, key), do: Map.get(request, key) || Map.get(request, to_string(key))

  defp unwrap_legacy_canonical_json(%{"canonical_json" => value} = json)
       when map_size(json) == 1 do
    value
  end

  defp unwrap_legacy_canonical_json(%{canonical_json: value} = json)
       when map_size(json) == 1 do
    value
  end

  defp unwrap_legacy_canonical_json(json), do: json

  defp normalize_url(url, provider) do
    sanitized_url = url |> to_string() |> Utils.sanitize_url()
    uri = URI.parse(sanitized_url)

    uri =
      if provider == :google and uri.query do
        query =
          uri.query
          |> URI.query_decoder()
          |> Enum.reject(fn {name, _value} -> name == "key" end)
          |> URI.encode_query()

        %{uri | query: if(query == "", do: nil, else: query)}
      else
        uri
      end

    uri =
      if provider == :azure do
        %{uri | scheme: "https", host: "fixture.azure.test", port: nil}
      else
        uri
      end

    uri =
      if provider == :google_vertex and uri.path do
        normalized_path =
          String.replace(uri.path, ~r{/projects/[^/]+/}, "/projects/fixture-project/")

        %{uri | path: normalized_path}
      else
        uri
      end

    URI.to_string(uri)
  end

  defp normalize_json(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} -> decoded
      {:error, _error} -> json
    end
  end

  defp normalize_json(json) do
    with {:ok, encoded} <- Jason.encode(json),
         {:ok, decoded} <- Jason.decode(encoded) do
      decoded
    else
      _error -> json
    end
  end

  defp first_difference(left, right, _path) when left == right, do: nil

  defp first_difference(left, right, path) when is_map(left) and is_map(right) do
    left
    |> Map.keys()
    |> Kernel.++(Map.keys(right))
    |> Enum.uniq()
    |> Enum.sort_by(&to_string/1)
    |> Enum.find_value(fn key ->
      cond do
        not Map.has_key?(left, key) -> {append_path(path, key), :missing, right[key]}
        not Map.has_key?(right, key) -> {append_path(path, key), left[key], :missing}
        true -> first_difference(left[key], right[key], append_path(path, key))
      end
    end)
  end

  defp first_difference(left, right, path) when is_list(left) and is_list(right) do
    if length(left) == length(right) do
      left
      |> Enum.zip(right)
      |> Enum.with_index()
      |> Enum.find_value(fn {{left_item, right_item}, index} ->
        first_difference(left_item, right_item, "#{path}[#{index}]")
      end)
    else
      {"#{path}.length", length(left), length(right)}
    end
  end

  defp first_difference(left, right, path), do: {path, left, right}

  defp append_path(path, key), do: "#{path}.#{key}"

  defp format_difference_value(value) do
    value
    |> inspect(limit: 10, printable_limit: 240)
    |> String.slice(0, 300)
  end

  defp summarize_multipart_part({key, {data, opts}}) when is_binary(data) and is_list(opts) do
    %{
      name: to_string(key),
      file: %{
        filename: Keyword.get(opts, :filename),
        content_type: Keyword.get(opts, :content_type),
        bytes: byte_size(data)
      }
    }
  end

  defp summarize_multipart_part({key, {%File.Stream{} = stream, opts}}) when is_list(opts) do
    %{
      name: to_string(key),
      file: %{
        filename: Keyword.get(opts, :filename, Path.basename(stream.path)),
        content_type: Keyword.get(opts, :content_type),
        bytes: Keyword.get(opts, :size, File.stat!(stream.path).size)
      }
    }
  end

  defp summarize_multipart_part({key, value}) do
    %{name: to_string(key), value: to_string(value)}
  end

  defp decode_request_body(body, headers) do
    case Jason.decode(body) do
      {:ok, decoded} ->
        decoded

      {:error, _error} ->
        %{
          "_fixture_body" => "non_json",
          "byte_size" => byte_size(body),
          "content_type" => Request.get_header(headers, "content-type")
        }
    end
  end

  defp billing_run? do
    System.get_env("REQ_LLM_BILLING_RUN") not in [nil, ""]
  end

  defp credential_fallback_allowed? do
    System.get_env("REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK") in ~w(1 true yes on)
  end

  defp provider_credential_missing?(model, request, exception) do
    operation = request.options[:operation] || request.private[:operation] || :chat

    case ProviderDispatch.get(model, operation) do
      {:ok, provider_module} ->
        function_exported?(provider_module, :credential_missing?, 1) and
          provider_module.credential_missing?(exception)

      _other ->
        false
    end
  end

  defp response_raw_wire_body(%Response{raw_body: raw}) when is_binary(raw), do: raw
  defp response_raw_wire_body(%Response{body: body}) when is_binary(body), do: body
  defp response_raw_wire_body(%Response{body: body}), do: Jason.encode!(body)

  defp load_optional_module(module) when is_atom(module) do
    case Code.ensure_loaded(module) do
      {:module, loaded} -> {:ok, loaded}
      {:error, _reason} -> :error
    end
  end

  defp encode_body(bin) when is_binary(bin), do: %{"b64" => Base.encode64(bin)}
  defp encode_body(other), do: other
end

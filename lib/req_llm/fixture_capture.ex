defmodule ReqLLM.FixtureCapture do
  @moduledoc false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Streaming.Fixtures.HTTPContext

  @sensitive_keys ~w(
    authorization x-api-key x-goog-api-key x-amz-security-token
    anthropic-api-key openai-api-key x-auth-token bearer
    api-key access-token cookie set-cookie
    anthropic-organization-id openai-organization
  )

  @type stream_facts :: %{
          required(:fixture_path) => Path.t() | nil,
          optional(:fixture_backend) => module(),
          required(:http_context) => term(),
          required(:canonical_json) => term(),
          required(:model) => term(),
          required(:raw_iodata) => list(),
          required(:raw_bytes) => non_neg_integer(),
          required(:fixture_saved?) => boolean()
        }

  @spec sensitive_header_keys() :: [String.t()]
  def sensitive_header_keys, do: @sensitive_keys

  @spec redact_headers(map() | [{term(), term()}] | term()) :: map() | term()
  def redact_headers(headers) when is_map(headers) do
    Enum.reduce(headers, %{}, fn {key, value}, acc ->
      k = String.downcase(to_string(key))
      val = if k in @sensitive_keys, do: redact_header_value(value, k), else: value
      Map.put(acc, k, val)
    end)
  end

  def redact_headers(headers) when is_list(headers), do: headers |> Map.new() |> redact_headers()
  def redact_headers(headers), do: headers

  @spec sanitize_headers(map() | [{term(), term()}] | term()) :: map() | term()
  def sanitize_headers(headers), do: redact_headers(headers)

  @spec attach_fixture(Request.t(), LLMDB.Model.t(), keyword()) :: Request.t()
  def attach_fixture(%Request{} = request, %LLMDB.Model{} = model, opts \\ []) do
    with_backend(request, & &1.attach_fixture(request, model, opts))
  end

  @spec maybe_replay_buffered(Request.t(), keyword()) ::
          {:replay, Request.t(), Response.t()} | {:live, Request.t()} | :no_fixture
  def maybe_replay_buffered(%Request{} = request, opts \\ []) do
    with_backend(:no_fixture, & &1.maybe_replay_buffered(request, opts))
  end

  @spec maybe_record_buffered(Request.t(), Response.t()) :: :ok
  def maybe_record_buffered(%Request{} = request, %Response{} = response) do
    with_backend(:ok, & &1.maybe_record_buffered(request, response))
  end

  @spec maybe_fallback_credential_error(Request.t(), term()) ::
          {:replay, Response.t()} | :no_fallback
  def maybe_fallback_credential_error(%Request{} = request, exception) do
    with_backend(:no_fallback, & &1.maybe_fallback_credential_error(request, exception))
  end

  @spec capture_canonical_json(Request.t()) :: term()
  def capture_canonical_json(%Request{} = request) do
    with_backend(nil, & &1.capture_canonical_json(request))
  end

  @spec save_streaming_fixture(HTTPContext.t(), Path.t() | nil, term(), term(), list()) :: :ok
  def save_streaming_fixture(%HTTPContext{} = ctx, path, canonical_json, model, chunks) do
    with_backend(:ok, & &1.save_streaming_fixture(ctx, path, canonical_json, model, chunks))
  end

  @spec observe_stream_event(Path.t(), term(), term(), term()) :: term()
  def observe_stream_event(path, context, request_body, event) do
    with_backend(:ok, & &1.observe_stream_event(path, context, request_body, event))
  end

  @spec stream_observer(Path.t() | nil, term(), Finch.Request.t() | Request.t(), module()) ::
          (term() -> term())
  def stream_observer(path, context, request, target \\ __MODULE__)
  def stream_observer(nil, _context, _request, _target), do: &noop_observer/1

  def stream_observer(path, context, request, target) do
    with_backend(&noop_observer/1, & &1.stream_observer(path, context, request, target))
  end

  @spec capture_chunk(Path.t() | nil, list(), non_neg_integer(), term()) ::
          {list(), non_neg_integer()}
  def capture_chunk(nil, raw_iodata, raw_bytes, _chunk), do: {raw_iodata, raw_bytes}

  def capture_chunk(path, raw_iodata, raw_bytes, chunk) do
    with_backend({raw_iodata, raw_bytes}, & &1.capture_chunk(path, raw_iodata, raw_bytes, chunk))
  end

  @spec save_stream(stream_facts()) :: boolean()
  def save_stream(facts), do: with_backend(facts.fixture_saved?, & &1.save_stream(facts))

  @spec record(:buffered, Path.t(), map(), Request.t(), Response.t()) :: :ok | no_return()
  def record(:buffered, path, encode_info, %Request{} = req, %Response{} = resp) do
    with_backend(:ok, & &1.record(:buffered, path, encode_info, req, resp))
  end

  @spec record(:stream, Path.t(), map(), HTTPContext.t(), term(), list()) :: :ok | no_return()
  def record(:stream, path, encode_info, %HTTPContext{} = ctx, model, chunks)
      when is_list(chunks) do
    with_backend(:ok, & &1.record(:stream, path, encode_info, ctx, model, chunks))
  end

  @spec record(:billing, Request.t(), Response.t()) :: {Request.t(), Response.t()}
  @spec record(:websocket, Path.t(), list()) :: :ok
  def record(:billing, %Request{} = request, %Response{} = response) do
    with_backend({request, response}, & &1.record(:billing, request, response))
  end

  def record(:websocket, path, frames) when is_binary(path) and is_list(frames) do
    with_backend(:ok, & &1.record(:websocket, path, frames))
  end

  @spec request_meta(:buffered | :stream | :billing, term(), term()) :: map()
  def request_meta(kind, target, canonical_json) when kind in [:buffered, :stream, :billing] do
    with_backend(%{}, & &1.request_meta(kind, target, canonical_json))
  end

  @spec response_meta(:buffered | :stream | :billing, term()) :: map()
  def response_meta(kind, target) when kind in [:buffered, :stream, :billing] do
    with_backend(%{}, & &1.response_meta(kind, target))
  end

  defp with_backend(default, fun) do
    case backend() do
      nil -> default
      mod -> fun.(mod)
    end
  end

  defp backend do
    case Application.get_env(:req_llm, :fixture_capture_backend) do
      mod when is_atom(mod) and not is_nil(mod) ->
        case Code.ensure_loaded(mod) do
          {:module, loaded} -> loaded
          {:error, _reason} -> nil
        end

      _other ->
        nil
    end
  end

  defp noop_observer(_event), do: :ok

  defp redact_header_value(value, key) when is_list(value), do: ["[REDACTED:#{key}]"]
  defp redact_header_value(_value, key), do: "[REDACTED:#{key}]"
end

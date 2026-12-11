defmodule ReqLLM.Test.Fixture do
  @moduledoc """
  HTTP fixture recording and replay support for ReqLLM tests.

  Bridges `ReqLLM.HTTP.Request` and `ReqLLM.HTTP.Response` with `ReqLLM.FixtureCapture`
  and `ReqLLM.Test.VCR` while preserving 100% on-disk compatibility with recorded JSON
  transcripts.
  """

  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.ProviderDispatch
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.Test.Billing.Capture, as: BillingCapture
  alias ReqLLM.Test.FixtureCaptureBackend
  alias ReqLLM.Test.VCR

  @doc """
  Saves a streaming fixture using `HTTPContext` from the Finch streaming pipeline.
  """
  @spec save_streaming_fixture(
          HTTPContext.t(),
          Path.t() | nil,
          term(),
          LLMDB.Model.t(),
          list()
        ) :: :ok
  def save_streaming_fixture(
        %HTTPContext{} = http_context,
        path,
        canonical_json,
        model,
        chunks
      ) do
    FixtureCapture.save_streaming_fixture(http_context, path, canonical_json, model, chunks)
  end

  @doc """
  Forwards a streaming lifecycle event to billing capture when active.
  """
  @spec observe_stream_event(Path.t(), term(), term(), term()) :: term()
  def observe_stream_event(path, context, request, event) do
    BillingCapture.observe_stream(path, context, request, event)
  end

  @doc """
  Attaches fixture metadata (`:req_llm_model`, `:fixture`, and canonical JSON) onto
  `request.private` when a `:fixture` option is configured.
  """
  @spec attach(Request.t(), LLMDB.Model.t(), keyword()) :: Request.t()
  def attach(%Request{} = request, %LLMDB.Model{} = model, opts \\ []) do
    FixtureCapture.attach_fixture(request, model, opts)
  end

  @doc """
  Resolves buffered fixture replay or recording metadata prior to HTTP execution.
  """
  @spec prepare_buffered(Request.t(), keyword()) ::
          {:replay, Request.t(), Response.t()} | {:live, Request.t()} | :no_fixture
  def prepare_buffered(%Request{} = request, opts \\ []) do
    FixtureCapture.maybe_replay_buffered(request, opts)
  end

  @doc """
  Records a buffered HTTP response in `:record` mode prior to provider response decoding.
  """
  @spec record_buffered(Request.t(), Response.t()) :: :ok
  def record_buffered(%Request{} = request, %Response{} = response) do
    FixtureCapture.maybe_record_buffered(request, response)
  end

  @doc """
  Attempts credential-missing fallback replay when `REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK`
  is enabled during live fixture recording.
  """
  @spec fallback_credential_error(Request.t(), term()) :: {:replay, Response.t()} | :no_fallback
  def fallback_credential_error(%Request{} = request, exception) do
    FixtureCapture.maybe_fallback_credential_error(request, exception)
  end

  @doc """
  Extracts canonical JSON for a `ReqLLM.HTTP.Request` body (including multipart `%File.Stream{}`
  metadata, pending `:json` options, and encoded JSON binaries).
  """
  @spec capture_canonical_json(Request.t()) :: term()
  def capture_canonical_json(%Request{} = request) do
    FixtureCapture.capture_canonical_json(request)
  end

  @doc """
  Loads a fixture file after verifying the recorded request matches the current request.
  """
  @spec handle_replay(Path.t(), LLMDB.Model.t(), Request.t()) :: {:ok, Response.t()}
  def handle_replay(path, model, %Request{} = request) do
    load_replay(path, model, request)
  end

  @doc """
  Verifies that a loaded transcript's recorded request matches the current `ReqLLM.HTTP.Request`.
  """
  @spec verify_replay_request!(map(), Request.t(), Path.t()) :: :ok
  def verify_replay_request!(transcript, %Request{} = request, path) do
    FixtureCaptureBackend.verify_replay_request!(transcript, request, path)
  end

  defp load_replay(path, model, %Request{} = request) do
    if not File.exists?(path) do
      raise """
      Fixture not found: #{path}
      Run the test once with REQ_LLM_FIXTURES_MODE=record to capture it.
      """
    end

    case VCR.load(path) do
      {:ok, transcript} ->
        verify_replay_request!(transcript, request, path)
        raw_body = VCR.replay_body(transcript)

        body =
          cond do
            VCR.streaming?(transcript) ->
              provider_mod = provider_module(model, request)
              VCR.replay_as_stream(transcript, provider_mod, model)

            skip_body_decode?(request) ->
              raw_body

            true ->
              VCR.replay_response_body(transcript)
          end

        {:ok,
         Response.new(
           status: VCR.status(transcript),
           headers: VCR.headers(transcript),
           body: body,
           raw_body: raw_body
         )}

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

  defp provider_module(model, %Request{} = request) do
    operation = request.private[:operation] || request.options[:operation] || :chat
    {:ok, provider_module} = ProviderDispatch.get(model, operation)
    provider_module
  end
end

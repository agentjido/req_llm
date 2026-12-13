defmodule ReqLLM.HTTP.Operation do
  @moduledoc false

  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Client, as: HTTPClient
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Provider.Options
  alias ReqLLM.Telemetry
  alias ReqLLM.TimeoutBudget

  @type decoder ::
          (HTTPResponse.t() -> {:ok, term()} | :ok | {:error, term()})
          | (Request.t(), HTTPResponse.t() -> {:ok, term()} | :ok | {:error, term()})

  @spec normalize_http_options(keyword()) :: {:ok, keyword()} | {:error, Exception.t()}
  defdelegate normalize_http_options(opts), to: Options

  @spec fetch_http_options(keyword()) :: {:ok, keyword()} | {:error, Exception.t()}
  def fetch_http_options(opts) when is_list(opts) do
    with {:ok, normalized} <- normalize_http_options(opts) do
      {:ok, Keyword.get(normalized, :http_options, [])}
    end
  end

  @spec resolve_receive_timeout(keyword(), keyword(), pos_integer()) :: pos_integer()
  def resolve_receive_timeout(opts, http_opts, default)
      when is_list(opts) and is_list(http_opts) do
    Keyword.get(opts, :receive_timeout) || Keyword.get(http_opts, :receive_timeout) || default
  end

  @spec build_request(keyword()) :: Request.t()
  def build_request(attrs) when is_list(attrs) do
    attrs
    |> Keyword.put_new(:finch, ReqLLM.Application.finch_name())
    |> Keyword.put_new(:redirect, false)
    |> maybe_default_pool_timeout()
    |> Request.new()
  end

  @spec request(Request.t(), keyword()) :: {:ok, HTTPResponse.t()} | {:error, term()}
  def request(%Request{} = req, opts \\ []) when is_list(opts) do
    if Keyword.get(opts, :rescue, false) do
      do_request_rescued(req, opts)
    else
      do_request(req, opts)
    end
  end

  @spec execute(Request.t(), keyword(), decoder()) :: {:ok, term()} | :ok | {:error, term()}
  def execute(%Request{} = req, opts \\ [], decode_fun)
      when is_list(opts) and (is_function(decode_fun, 1) or is_function(decode_fun, 2)) do
    on_error = Keyword.get(opts, :on_decode_error, & &1)

    dispatch(
      req,
      Telemetry.request_context(req),
      opts,
      &finish_response(&1, &2, decode_fun, &3, on_error)
    )
  end

  defp do_request_rescued(req, opts) do
    do_request(req, opts)
  rescue
    error -> {:error, error}
  end

  defp do_request(req, opts) do
    dispatch(
      req,
      Telemetry.request_context(req),
      Keyword.take(opts, [:deadline, :opts, :http_options]),
      &raw_response/3
    )
  end

  defp raw_response(_request, response, nil), do: {:ok, response}

  defp raw_response(request, response, context) do
    if response.status in 200..299 do
      Telemetry.stop_request(context, response)
    else
      Telemetry.exception_request(context, HTTPErrorMapping.from_http_response(request, response))
    end

    {:ok, response}
  end

  @doc false
  def dispatch(req, context, opts, finish) do
    {tracked, started} = start_telemetry(req, context)

    deadline =
      Keyword.get_lazy(opts, :deadline, fn ->
        TimeoutBudget.deadline(Keyword.get(opts, :opts, []))
      end)

    result =
      case fixture_state(tracked, opts[:fixture_opts]) do
        {:replay, request, response} -> {:ok, request, response}
        {:live, request} -> send_request(request, deadline, opts, true)
        :no_fixture -> send_request(tracked, deadline, opts, false)
      end

    case result do
      {:ok, request, response} -> finish.(request, response, started)
      {:error, error} -> fail(error, started, Keyword.get(opts, :on_transport_error, & &1))
    end
  end

  defp fail(reason, context, normalize) do
    error = normalize.(reason)
    if context, do: Telemetry.exception_request(context, error)
    {:error, error}
  end

  defp start_telemetry(req, nil), do: {req, nil}

  defp start_telemetry(req, context) do
    started = Telemetry.start_request(context, req)

    tracked =
      req
      |> Telemetry.put_request_context(started)
      |> Request.put_option(:telemetry_context, started)

    {tracked, started}
  end

  defp fixture_state(_, nil), do: :no_fixture

  defp fixture_state(req, :generation) do
    if is_nil(Request.get_option(req, :adapter)),
      do: FixtureCapture.maybe_replay_buffered(req),
      else: :no_fixture
  end

  defp fixture_state(req, opts), do: FixtureCapture.maybe_replay_buffered(req, opts)

  defp send_request(req, deadline, opts, record?) do
    generation? = opts[:fixture_opts] == :generation
    transport = if generation?, do: %{req | post_decode: nil}, else: req
    http = Keyword.get(opts, :http_options, [])

    case TimeoutBudget.run(deadline, fn active ->
           HTTPClient.request(transport, Keyword.put(http, :deadline, active))
         end) do
      {:ok, response} ->
        if record?, do: FixtureCapture.maybe_record_buffered(req, response)
        {:ok, req, response}

      {:error, reason} = error when generation? and record? ->
        case FixtureCapture.maybe_fallback_credential_error(req, reason) do
          {:replay, response} ->
            {:ok, Request.put_private(req, :llm_fixture_replay, true), response}

          :no_fallback ->
            error
        end

      {:error, _} = error ->
        error
    end
  end

  defp finish_response(request, response, decode_fun, telemetry_ctx, on_decode_error) do
    case invoke_decoder(decode_fun, request, response) do
      {:ok, decoded} ->
        if telemetry_ctx, do: Telemetry.stop_request(telemetry_ctx, %{response | body: decoded})
        {:ok, decoded}

      :ok ->
        if telemetry_ctx, do: Telemetry.stop_request(telemetry_ctx, response)
        :ok

      {:error, error} ->
        fail(error, telemetry_ctx, on_decode_error)
    end
  end

  defp invoke_decoder(fun, _request, response) when is_function(fun, 1), do: fun.(response)

  defp invoke_decoder(fun, request, response) when is_function(fun, 2) do
    fun.(request, response)
  end

  defp maybe_default_pool_timeout(attrs) do
    case {Keyword.get(attrs, :receive_timeout), Keyword.has_key?(attrs, :pool_timeout)} do
      {timeout, false} when not is_nil(timeout) -> Keyword.put(attrs, :pool_timeout, timeout)
      _ -> attrs
    end
  end
end

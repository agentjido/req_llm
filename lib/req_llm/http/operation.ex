defmodule ReqLLM.HTTP.Operation do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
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
  def normalize_http_options(opts) when is_list(opts) do
    {:ok, Options.normalize_http_options!(opts)}
  rescue
    error in Parameter -> {:error, error}
  end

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
    {tracked_req, telemetry_ctx} = start_telemetry(req)
    deadline = resolve_deadline(opts)
    http_opts = Keyword.get(opts, :http_options, [])
    fixture_opts = Keyword.get(opts, :fixture_opts)
    on_transport_error = Keyword.get(opts, :on_transport_error, & &1)
    on_decode_error = Keyword.get(opts, :on_decode_error, & &1)

    case run_or_replay(tracked_req, fixture_opts, http_opts, deadline) do
      {:ok, %HTTPResponse{} = response, live_request, record?} ->
        if record?, do: FixtureCapture.maybe_record_buffered(live_request, response)
        finish_response(live_request, response, decode_fun, telemetry_ctx, on_decode_error)

      {:error, error} ->
        normalized = on_transport_error.(error)
        if telemetry_ctx, do: Telemetry.exception_request(telemetry_ctx, normalized)
        {:error, normalized}
    end
  end

  defp do_request_rescued(req, opts) do
    do_request(req, opts)
  rescue
    error -> {:error, error}
  end

  defp do_request(req, opts) do
    {tracked_req, telemetry_ctx} = start_telemetry(req)
    deadline = resolve_deadline(opts)
    http_opts = Keyword.get(opts, :http_options, [])

    case run_http(tracked_req, http_opts, deadline) do
      {:ok, %HTTPResponse{status: status} = resp} when status in 200..299 ->
        if telemetry_ctx, do: Telemetry.stop_request(telemetry_ctx, resp)
        {:ok, resp}

      {:ok, %HTTPResponse{} = resp} ->
        if telemetry_ctx do
          err = HTTPErrorMapping.from_http_response(tracked_req, resp)
          Telemetry.exception_request(telemetry_ctx, err)
        end

        {:ok, resp}

      {:error, error} ->
        if telemetry_ctx, do: Telemetry.exception_request(telemetry_ctx, error)
        {:error, error}
    end
  end

  defp start_telemetry(%Request{} = req) do
    telemetry_ctx =
      case Telemetry.request_context(req) do
        nil -> nil
        context -> Telemetry.start_request(context, req)
      end

    tracked_req =
      if telemetry_ctx do
        req
        |> Telemetry.put_request_context(telemetry_ctx)
        |> Request.put_option(:telemetry_context, telemetry_ctx)
      else
        req
      end

    {tracked_req, telemetry_ctx}
  end

  defp resolve_deadline(opts) do
    case Keyword.fetch(opts, :deadline) do
      {:ok, deadline} -> deadline
      :error -> TimeoutBudget.deadline(Keyword.get(opts, :opts, []))
    end
  end

  defp run_or_replay(request, nil, http_opts, deadline) do
    case run_http(request, http_opts, deadline) do
      {:ok, %HTTPResponse{} = response} -> {:ok, response, request, false}
      {:error, error} -> {:error, error}
    end
  end

  defp run_or_replay(request, fixture_opts, http_opts, deadline) do
    case FixtureCapture.maybe_replay_buffered(request, fixture_opts) do
      {:replay, replayed_request, %HTTPResponse{} = response} ->
        {:ok, response, replayed_request, false}

      {:live, live_request} ->
        case run_http(live_request, http_opts, deadline) do
          {:ok, %HTTPResponse{} = response} -> {:ok, response, live_request, true}
          {:error, error} -> {:error, error}
        end

      :no_fixture ->
        case run_http(request, http_opts, deadline) do
          {:ok, %HTTPResponse{} = response} -> {:ok, response, request, false}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp run_http(request, http_opts, deadline) do
    TimeoutBudget.run(deadline, fn budget_deadline ->
      HTTPClient.request(request, Keyword.put(http_opts, :deadline, budget_deadline))
    end)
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
        normalized = on_decode_error.(error)
        if telemetry_ctx, do: Telemetry.exception_request(telemetry_ctx, normalized)
        {:error, normalized}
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

defmodule ReqLLM.Streaming.FinchClient do
  @moduledoc """
  Finch HTTP client for ReqLLM streaming operations.

  Delegates HTTP request encoding, `before_attempt` hooks, `FinchRequestAdapter`,
  `on_finch_request`, pool setup, pre-first-chunk retries, `TimeoutBudget` clamping,
  and `status >= 400` error buffering to `ReqLLM.HTTP.Client.stream/4`, forwarding
  stream events to `ReqLLM.StreamServer`.
  """

  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.ErrorMapping
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.RetryPolicy
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Provider.HTTPRequest, as: ProviderRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Streaming.Fixtures
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.StreamServer

  require Logger
  require ReqLLM.Debug, as: Debug

  @doc """
  Starts a streaming HTTP request and forwards events to `StreamServer`.
  """
  @spec start_stream(
          module(),
          LLMDB.Model.t(),
          ReqLLM.Context.t(),
          keyword(),
          pid(),
          atom()
        ) :: {:ok, pid(), HTTPContext.t(), any()} | {:error, term()}
  def start_stream(
        provider_mod,
        model,
        context,
        opts,
        stream_server_pid,
        finch_name \\ ReqLLM.Finch
      ) do
    start_request(provider_mod, model, context, opts, stream_server_pid, finch_name)
  end

  @doc false
  def start_planned_stream(plan, context, opts, stream_server_pid, finch_name) do
    start_request(plan, plan.model, context, opts, stream_server_pid, finch_name)
  end

  defp start_request(source, model, context, opts, stream_server_pid, finch_name) do
    with {:ok, normalized} <- Options.normalize_http_options(opts, :keyword, source) do
      dispatch_stream(source, model, context, normalized, stream_server_pid, finch_name)
    end
  end

  defp dispatch_stream(source, model, context, opts, stream_server_pid, finch_name) do
    fixture_decision =
      if stream_adapter_configured?(opts) do
        :no_fixture
      else
        Fixtures.replay_path(model, opts)
      end

    case fixture_decision do
      {:fixture, fixture_path} ->
        Debug.dbug(
          fn ->
            test_name = Keyword.get(opts, :fixture, Path.basename(fixture_path, ".json"))
            "step: model=#{LLMDB.Model.spec(model)}, name=#{test_name}"
          end,
          component: :streaming
        )

        start_fixture_replay(fixture_path, stream_server_pid)

      :no_fixture ->
        with {:ok, prepared, http_context, canonical_json} <-
               prepare_normalized_stream(source, model, context, opts, finch_name),
             {:ok, task_pid} <-
               start_streaming_task(
                 prepared,
                 stream_server_pid,
                 http_context,
                 Fixtures.capture_path(model, opts)
               ) do
          {:ok, task_pid, http_context, canonical_json}
        end
    end
  end

  @doc false
  @spec build_stream_request(
          module() | {:default, module()},
          LLMDB.Model.t(),
          ReqLLM.Context.t(),
          keyword(),
          atom()
        ) ::
          {:ok, Finch.Request.t(), HTTPContext.t(), any()} | {:error, term()}
  def build_stream_request(provider_mod, model, context, opts, finch_name) do
    with {:ok, prepared, http_context, canonical_json} <-
           prepare_stream_request(provider_mod, model, context, opts, finch_name) do
      {:ok, prepared.finch_request, http_context, canonical_json}
    end
  end

  @doc false
  @spec prepare_stream_request(
          module() | ReqLLM.RequestPlan.t() | {:default, module()},
          LLMDB.Model.t(),
          ReqLLM.Context.t(),
          keyword(),
          atom()
        ) ::
          {:ok, Client.prepared_stream(), HTTPContext.t(), any()} | {:error, term()}
  def prepare_stream_request(source, model, context, opts, finch_name) do
    case Options.normalize_http_options(opts, :keyword, source) do
      {:ok, normalized} ->
        prepare_normalized_stream(source, model, context, normalized, finch_name)

      {:error, error} ->
        {:error, {:build_request_failed, error}}
    end
  end

  defp prepare_normalized_stream(source, model, context, normalized_opts, finch_name) do
    stream_opts = Keyword.put(normalized_opts, :stream, true)

    with {:ok, request} <- stream_request(source, model, context, stream_opts, finch_name),
         {:ok, prepared} <- prepare_attempt(request, normalized_opts, finch_name) do
      http_context = HTTPContext.from_finch_request(prepared.finch_request)
      canonical_json = Fixtures.canonical_json_from_finch_request(prepared.finch_request)
      {:ok, prepared, http_context, canonical_json}
    else
      {:error, reason} ->
        Logger.error("Provider failed to build streaming request: #{inspect(reason)}")
        {:error, {:provider_build_failed, reason}}
    end
  rescue
    error ->
      Logger.error("Failed to build streaming request: #{inspect(error)}")
      {:error, {:build_request_failed, error}}
  end

  defp stream_request({:default, provider}, model, context, opts, _finch_name),
    do: prepare_request(provider, model, context, opts)

  defp stream_request(source, model, context, opts, finch_name) do
    provider = if is_atom(source), do: source, else: source.provider_module

    if Code.ensure_loaded?(provider) and function_exported?(provider, :attach_stream, 4) and
         provider.__info__(:attributes)[:req_llm_default_stream] != [true] do
      case provider.attach_stream(model, context, opts, finch_name) do
        {:ok, %Finch.Request{} = request} ->
          {:ok, request}

        {:error, _} = error ->
          error

        _ ->
          {:error,
           ReqLLM.Error.Invalid.Provider.exception(
             message:
               "#{inspect(provider)}.attach_stream/4 must return {:ok, %Finch.Request{}} or {:error, reason}"
           )}
      end
    else
      prepare_request(source, model, context, opts)
    end
  end

  defp prepare_attempt(%Request{} = request, opts, pool) do
    request |> attach_stream_opts(opts, pool) |> Client.prepare_stream()
  end

  defp prepare_attempt(%Finch.Request{} = request, opts, pool) do
    uri = %URI{
      scheme: to_string(request.scheme),
      host: request.host,
      port: request.port,
      path: request.path,
      query: request.query
    }

    metadata = Map.take(request, [:private, :unix_socket, :pool_tag])

    Request.new(
      method: request.method,
      url: uri,
      headers: request.headers,
      body: request.body,
      private: %{finch_metadata: metadata}
    )
    |> ProviderRequest.with_hooks(opts, ProviderRequest.extract_http_options(opts))
    |> attach_stream_opts(opts, pool)
    |> Client.prepare_stream(request)
  end

  defp prepare_request(%ReqLLM.RequestPlan{} = plan, _model, context, opts) do
    normalized = %{
      plan
      | transport: :finch,
        options: opts,
        validated_http_options: Keyword.fetch(opts, :http_options)
    }

    Adapter.prepare_request(normalized, context)
  end

  defp prepare_request(host, model, context, opts),
    do: Adapter.prepare_request(host, Keyword.get(opts, :operation, :chat), model, context, opts)

  @doc false
  @spec run_stream(Client.prepared_stream(), pid()) :: :ok | {:error, term()}
  def run_stream(prepared, stream_server_pid) do
    execute_client_stream(prepared, stream_server_pid, fn _ -> :ok end)
  end

  @doc false
  @spec stream_options(map(), keyword()) :: keyword()
  def stream_options(canonical, opts) do
    effective = opts |> Enum.reverse() |> Map.new() |> stream_defaults(canonical)
    {_, settings, _} = Pool.resolve_finch_options(Map.delete(effective, :finch), [])
    Keyword.put(settings, :max_retries, effective.max_retries)
  end

  defp stream_defaults(options, canonical) do
    options =
      Map.put_new_lazy(options, :receive_timeout, fn ->
        ProviderRequest.default_chat_receive_timeout(canonical, true)
      end)

    options
    |> Map.put_new_lazy(:pool_timeout, fn ->
      Application.get_env(
        :req_llm,
        :stream_pool_timeout,
        Pool.default_pool_timeout(options.receive_timeout)
      )
    end)
    |> Map.put_new_lazy(:max_retries, &RetryPolicy.default_max_retries/0)
    |> put_pool_strategy()
  end

  defp put_pool_strategy(options) do
    case Application.fetch_env(:req_llm, :stream_pool_strategy) do
      {:ok, strategy} when not is_nil(strategy) -> Map.put_new(options, :pool_strategy, strategy)
      _ -> options
    end
  end

  defp start_fixture_replay(fixture_path, stream_server_pid) do
    case Code.ensure_loaded(ReqLLM.Test.VCR) do
      {:module, vcr} ->
        {:ok, task_pid} =
          Function.capture(vcr, :replay_into_stream_server, 2).(fixture_path, stream_server_pid)

        Process.link(task_pid)

        http_context = %HTTPContext{
          url: "fixture://#{fixture_path}",
          method: :post,
          req_headers: %{},
          status: 200,
          resp_headers: %{}
        }

        transcript = Function.capture(vcr, :load!, 1).(fixture_path)
        canonical_json = Map.get(transcript.request, :canonical_json, %{})
        {:ok, task_pid, http_context, canonical_json}

      {:error, _} ->
        {:error, :vcr_not_available}
    end
  end

  defp start_streaming_task(prepared, stream_server_pid, http_context, fixture_path) do
    task =
      Task.Supervisor.async(ReqLLM.TaskSupervisor, fn ->
        observer =
          FixtureCapture.stream_observer(fixture_path, http_context, prepared.finch_request)

        observer.(:request)
        execute_client_stream(prepared, stream_server_pid, observer)
      end)

    {:ok, task.pid}
  rescue
    error ->
      Logger.error("Failed to start streaming task: #{inspect(error)}")
      {:error, {:task_start_failed, error}}
  end

  defp execute_client_stream(prepared, stream_server_pid, observer) do
    callback = fn
      {:trailers, _trailers}, acc ->
        acc

      event, acc ->
        observer.(event)
        StreamServer.safe_http_event(stream_server_pid, event)
        acc
    end

    try do
      case Client.stream_prepared(
             prepared,
             :ok,
             callback,
             &StreamServer.retry_event(stream_server_pid, &1)
           ) do
        {:ok, _acc} ->
          :ok

        {:error, reason} ->
          observer.({:error, reason})
          forward_stream_failure(stream_server_pid, reason)
      end
    catch
      :exit, reason -> forward_stream_failure(stream_server_pid, {:exit, reason})
      kind, reason -> forward_stream_failure(stream_server_pid, {kind, reason})
    end
  end

  defp attach_stream_opts(%Request{} = request, opts, finch_name) do
    request = ProviderRequest.stream_request(request, opts)
    effective = request.options
    deadline = opts[:deadline] || opts[:total_timeout_deadline]

    options =
      effective
      |> stream_defaults(effective[:json])
      |> put_finch_name(finch_name)
      |> then(fn options ->
        if deadline, do: Map.put(options, :deadline, deadline), else: options
      end)

    %{request | options: options}
  end

  defp put_finch_name(options, ReqLLM.Finch), do: Map.put_new(options, :finch, ReqLLM.Finch)
  defp put_finch_name(options, finch_name), do: Map.put(options, :finch, finch_name)

  defp stream_adapter_configured?(opts) do
    not is_nil(opts[:adapter] || opts[:http_options][:adapter])
  end

  defp forward_stream_failure(stream_server_pid, reason) do
    case ErrorMapping.log_stream_failure(reason) do
      :cancelled -> StreamServer.safe_http_event(stream_server_pid, {:cancelled, reason})
      _classification -> StreamServer.safe_http_event(stream_server_pid, {:error, reason})
    end

    {:error, reason}
  end
end

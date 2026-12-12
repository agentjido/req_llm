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
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.Options
  alias ReqLLM.RetryPolicy
  alias ReqLLM.Streaming.{Failure, Fixtures}
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.StreamServer

  require Logger
  require ReqLLM.Debug, as: Debug

  @http_request_key :req_llm_http_request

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
    fixture_decision =
      if stream_adapter_configured?(opts) do
        :no_fixture
      else
        maybe_replay_fixture(model, opts)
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
        with {:ok, finch_request, http_context, canonical_json} <-
               build_stream_request(provider_mod, model, context, opts, finch_name),
             {:ok, task_pid} <-
               start_streaming_task(
                 finch_request,
                 stream_server_pid,
                 finch_name,
                 http_context,
                 maybe_capture_fixture(model, opts),
                 opts
               ) do
          {:ok, task_pid, http_context, canonical_json}
        end
    end
  end

  @doc false
  @spec build_stream_request(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
          {:ok, Finch.Request.t(), HTTPContext.t(), any()} | {:error, term()}
  def build_stream_request(provider_mod, model, context, opts, finch_name) do
    normalized_opts = Options.normalize_http_options!(opts)
    operation = Keyword.get(normalized_opts, :operation, :chat)
    stream_opts = Keyword.put(normalized_opts, :stream, true)

    with {:ok, %Request{} = http_request} <-
           provider_mod.prepare_request(operation, model, context, stream_opts),
         merged_request = attach_stream_opts(http_request, normalized_opts, finch_name),
         {:ok, prepared_request, finch_request} <- Client.build_stream_preview(merged_request) do
      final_request =
        Finch.Request.put_private(finch_request, @http_request_key, prepared_request)

      http_context = Fixtures.HTTPContext.from_finch_request(final_request)
      canonical_json = Fixtures.canonical_json_from_finch_request(final_request)
      {:ok, final_request, http_context, canonical_json}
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

  @doc false
  @spec run_stream(Finch.Request.t(), pid(), atom(), keyword()) :: :ok | {:error, term()}
  def run_stream(%Finch.Request{} = finch_request, stream_server_pid, finch_name, opts) do
    http_request = extract_http_request(finch_request, opts)

    stream_opts =
      build_client_stream_opts(http_request, finch_request, stream_server_pid, finch_name, opts)

    execute_client_stream(http_request, stream_server_pid, stream_opts, fn _ -> :ok end)
  end

  @doc false
  @spec stream_options(map(), keyword()) :: keyword()
  def stream_options(canonical, opts) do
    receive_timeout = Keyword.get(opts, :receive_timeout, default_receive_timeout(canonical))

    pool_timeout_override =
      case Keyword.fetch(opts, :pool_timeout) do
        {:ok, timeout} ->
          [pool_timeout: timeout]

        :error ->
          case Application.fetch_env(:req_llm, :stream_pool_timeout) do
            {:ok, timeout} -> [pool_timeout: timeout]
            :error -> []
          end
      end

    extra_opts =
      [receive_timeout: receive_timeout]
      |> Kernel.++(pool_timeout_override)
      |> maybe_put_option(:request_timeout, Keyword.get(opts, :request_timeout))
      |> maybe_put_option(:pool_strategy, pool_strategy(opts))

    {_finch_name, resolved_finch_opts, _build_opts} = Pool.resolve_finch_options(%{}, extra_opts)

    Keyword.put(
      resolved_finch_opts,
      :max_retries,
      Keyword.get(opts, :max_retries, RetryPolicy.default_max_retries())
    )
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

  defp start_streaming_task(
         finch_request,
         stream_server_pid,
         finch_name,
         http_context,
         fixture_path,
         opts
       ) do
    http_request = extract_http_request(finch_request, opts)

    stream_opts =
      build_client_stream_opts(http_request, finch_request, stream_server_pid, finch_name, opts)

    task =
      Task.Supervisor.async(ReqLLM.TaskSupervisor, fn ->
        observer = FixtureCapture.stream_observer(fixture_path, http_context, finch_request)
        observer.(:request)
        execute_client_stream(http_request, stream_server_pid, stream_opts, observer)
      end)

    {:ok, task.pid}
  rescue
    error ->
      Logger.error("Failed to start streaming task: #{inspect(error)}")
      {:error, {:task_start_failed, error}}
  end

  defp execute_client_stream(http_request, stream_server_pid, stream_opts, observer) do
    callback = fn
      {:trailers, _trailers}, acc ->
        acc

      event, acc ->
        observer.(event)
        safe_http_event(stream_server_pid, event)
        acc
    end

    try do
      case Client.stream(http_request, :ok, callback, stream_opts) do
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

  defp build_client_stream_opts(
         http_request,
         finch_request,
         stream_server_pid,
         finch_name,
         opts
       ) do
    canonical = Fixtures.canonical_json_from_finch_request(finch_request)
    effective_opts = inherit_provider_receive_timeout(opts, http_request.options)
    resolved_finch = resolve_finch_name(http_request.options, finch_name)
    deadline = Keyword.get(opts, :deadline) || Keyword.get(opts, :total_timeout_deadline)

    canonical
    |> stream_options(effective_opts)
    |> Keyword.put(:finch, resolved_finch)
    |> Keyword.put(:on_retry, &StreamServer.retry_event(stream_server_pid, &1))
    |> maybe_put_option(:deadline, deadline)
    |> maybe_put_option(:total_timeout, Keyword.get(opts, :total_timeout))
    |> maybe_put_option(:retry, Keyword.get(opts, :retry))
    |> maybe_put_option(:retry_delay, Keyword.get(opts, :retry_delay))
  end

  defp inherit_provider_receive_timeout(opts, request_options) do
    case {Keyword.has_key?(opts, :receive_timeout), Map.get(request_options, :receive_timeout)} do
      {false, timeout} when not is_nil(timeout) -> Keyword.put(opts, :receive_timeout, timeout)
      _other -> opts
    end
  end

  defp attach_stream_opts(%Request{} = http_request, opts, finch_name) do
    merged_options =
      http_request.options
      |> Map.merge(extract_http_options(opts))
      |> put_finch_name(finch_name)

    updated = %{http_request | options: merged_options}

    if is_nil(updated.on_finch_request) and is_nil(Map.get(updated.options, :on_finch_request)) do
      case Keyword.get(opts, :on_finch_request) do
        nil -> updated
        hook -> %{updated | on_finch_request: hook}
      end
    else
      updated
    end
  end

  defp put_finch_name(options, ReqLLM.Finch), do: Map.put_new(options, :finch, ReqLLM.Finch)
  defp put_finch_name(options, finch_name), do: Map.put(options, :finch, finch_name)

  defp resolve_finch_name(options, ReqLLM.Finch), do: Map.get(options, :finch, ReqLLM.Finch)
  defp resolve_finch_name(_options, finch_name), do: finch_name

  defp extract_http_request(%Finch.Request{} = finch_request, opts) do
    http_options = extract_http_options(opts)

    case Map.get(finch_request.private, @http_request_key) do
      %Request{} = http_request ->
        Request.merge_options(http_request, http_options)

      _other ->
        finch_request_to_http_request(finch_request, http_options)
    end
  end

  defp finch_request_to_http_request(%Finch.Request{} = finch_request, http_options) do
    url =
      %URI{
        scheme: Atom.to_string(finch_request.scheme),
        host: finch_request.host,
        port: finch_request.port,
        path: finch_request.path,
        query: finch_request.query
      }
      |> URI.to_string()

    Request.new(
      method: finch_request.method,
      url: url,
      headers: finch_request.headers,
      body: finch_request.body,
      options: http_options
    )
  end

  defp stream_adapter_configured?(opts) do
    opts |> extract_http_options() |> Map.get(:adapter) != nil
  end

  defp extract_http_options(opts) do
    top_level = Keyword.take(opts, [:connect_options, :inet6, :pool_max_idle_time, :adapter])
    explicit = Keyword.get(opts, :http_options) || []
    top_level |> Map.new() |> Map.merge(Map.new(explicit))
  end

  defp forward_stream_failure(stream_server_pid, reason) do
    case Failure.log(reason) do
      :cancelled -> safe_http_event(stream_server_pid, {:cancelled, reason})
      _classification -> safe_http_event(stream_server_pid, {:error, reason})
    end

    {:error, reason}
  end

  defp maybe_replay_fixture(model, opts) do
    case Code.ensure_loaded(ReqLLM.Test.Fixtures) do
      {:module, mod} -> mod.replay_path(model, opts)
      {:error, _} -> :no_fixture
    end
  end

  defp maybe_capture_fixture(model, opts) do
    case Code.ensure_loaded(ReqLLM.Test.Fixtures) do
      {:module, mod} -> mod.capture_path(model, opts)
      {:error, _} -> nil
    end
  end

  defp has_thinking_enabled?(%{"thinking" => %{"type" => "enabled"}}), do: true
  defp has_thinking_enabled?(%{"generationConfig" => %{"thinkingConfig" => _}}), do: true
  defp has_thinking_enabled?(_canonical), do: false

  defp default_receive_timeout(canonical) do
    if has_thinking_enabled?(canonical) do
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
    else
      Application.get_env(
        :req_llm,
        :stream_receive_timeout,
        Application.get_env(:req_llm, :receive_timeout, 30_000)
      )
    end
  end

  defp safe_http_event(server, event) do
    StreamServer.http_event(server, event)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:normal, _} -> :ok
    :exit, {:shutdown, _} -> :ok
    :exit, {{:shutdown, _}, _} -> :ok
  end

  defp maybe_put_option(opts, _key, nil), do: opts
  defp maybe_put_option(opts, key, value), do: Keyword.put(opts, key, value)

  defp pool_strategy(opts) do
    Keyword.get(opts, :pool_strategy, Application.get_env(:req_llm, :stream_pool_strategy))
  end
end

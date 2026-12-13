defmodule ReqLLM.HTTP.Client do
  @moduledoc """
  Finch-native HTTP execution engine for buffered requests and streaming responses.

  Supports request option encoding (`:json`, `:form`, `:form_multipart`, `:auth`,
  `:compressed`), per-attempt `before_attempt` hooks, `FinchRequestAdapter` and
  `on_finch_request` callbacks, connection pool normalization via `ReqLLM.HTTP.Pool`,
  opt-in buffered redirects with cross-origin credential stripping, bounded retries
  aligned with retry policy and timeout budget, bounded response
  decompression, JSON decoding, optional `post_decode` hooks, and pluggable test
  adapters.
  """

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Multipart
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.RetryPolicy
  alias ReqLLM.Telemetry
  alias ReqLLM.TimeoutBudget

  @redirect_statuses [301, 302, 303, 307, 308]
  @default_max_redirects 10
  @sensitive_redirect_params ["key", "api_key", "access_token"]

  @type stream_event ::
          {:status, non_neg_integer()}
          | {:headers, [{String.t(), String.t()}]}
          | {:data, binary()}
          | {:trailers, [{String.t(), String.t()}]}

  @type stream_callback :: (stream_event(), term() -> term())

  @doc """
  Executes a buffered HTTP request and returns `{:ok, %ReqLLM.HTTP.Response{}}`
  or `{:error, exception}`.
  """
  @spec request(Request.t() | keyword() | map()) ::
          {:ok, Response.t()} | {:error, Exception.t()}
  def request(req), do: request(req, [])

  @doc """
  Executes a buffered HTTP request with additional request attributes or options.
  """
  @spec request(Request.t() | keyword() | map(), keyword() | map()) ::
          {:ok, Response.t()} | {:error, Exception.t()}
  def request(req, extra_opts) when is_list(extra_opts) or is_map(extra_opts) do
    prepared = req |> Request.new() |> merge_extra_opts(extra_opts)

    case prepare_static_request(prepared, :buffered) do
      {:ok, prepared_req} ->
        run_buffered_with_budget(prepared_req, fn deadline ->
          ctx = build_ctx(:buffered, prepared_req, deadline)
          execute_buffered_with_redirects(prepared_req, ctx, 0)
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Executes a streaming HTTP request in the caller process, invoking `fun` with
  `{:status, status}`, `{:headers, headers}`, `{:data, chunk}`, and
  `{:trailers, trailers}` events.

  Buffers HTTP `status >= 400` frames until retry eligibility is resolved, allowing
  pre-first-chunk retries without leaking error frames to `fun`.
  """
  @spec stream(
          Request.t() | keyword() | map(),
          term(),
          stream_callback(),
          keyword() | map()
        ) :: {:ok, term()} | {:error, Exception.t()}
  def stream(req, acc, fun, extra_opts \\ [])
      when is_function(fun, 2) and (is_list(extra_opts) or is_map(extra_opts)) do
    prepared = req |> Request.new() |> merge_extra_opts(extra_opts)

    with {:ok, prepared_req} <- prepare_static_request(prepared, :stream),
         {:ok, deadline} <- resolve_stream_deadline(prepared_req.options) do
      execute_stream_retry_loop(
        prepared_req,
        acc,
        fun,
        build_ctx(:stream, prepared_req, deadline),
        0
      )
    end
  end

  @type prepared_stream :: %{
          request: Request.t(),
          first_attempt: Request.t(),
          finch_request: Finch.Request.t(),
          pool_options: keyword() | nil
        }

  @doc false
  @spec prepare_stream(Request.t()) :: {:ok, prepared_stream()} | {:error, term()}
  def prepare_stream(%Request{} = request) do
    with {:ok, base} <- prepare_static_request(request, :stream),
         {:ok, attempt} <- Request.run_before_attempt(base),
         {:ok, _, _, finch, pool} <-
           build_and_prepare_finch_request(attempt, :infinity,
             skip_pool?: not is_nil(attempt.options[:adapter]),
             raw_http2_error?: true
           ) do
      {:ok, %{request: base, first_attempt: attempt, finch_request: finch, pool_options: pool}}
    end
  end

  @doc false
  @spec stream_prepared(prepared_stream(), term(), stream_callback(), function()) ::
          {:ok, term()} | {:error, term()}
  def stream_prepared(%{request: request} = prepared, acc, fun, on_retry) do
    with {:ok, deadline} <- resolve_stream_deadline(request.options) do
      ctx = build_ctx(:stream, request, deadline, prepared)

      notify = fn event ->
        on_retry.(event)
        if is_function(ctx.on_retry, 1), do: ctx.on_retry.(event)
      end

      execute_stream_retry_loop(request, acc, fun, %{ctx | on_retry: notify}, 0)
    end
  end

  defp merge_extra_opts(%Request{} = request, []), do: request
  defp merge_extra_opts(%Request{} = request, opts) when map_size(opts) == 0, do: request

  defp merge_extra_opts(%Request{} = request, extra_opts) do
    {struct_attrs, option_attrs} = extra_opts |> Map.new() |> Map.split(Request.struct_keys())

    request
    |> apply_struct_overrides(struct_attrs)
    |> Request.merge_options(option_attrs)
  end

  defp apply_struct_overrides(request, attrs) when map_size(attrs) == 0, do: request

  defp apply_struct_overrides(request, attrs) do
    Enum.reduce(attrs, request, fn
      {:headers, headers}, req -> Request.put_headers(req, headers)
      {:options, options}, req -> Request.merge_options(req, options)
      {:private, private}, req -> %{req | private: Map.merge(req.private, Map.new(private))}
      {:params, params}, req -> %{req | params: merge_params(req.params, params)}
      {:before_attempt, hook}, req -> Request.append_before_attempt(req, hook)
      {:on_finch_request, hook}, req -> append_finch_hooks(req, hook)
      {:post_decode, hook}, req -> Request.append_post_decode(req, hook)
      {key, value}, req -> Map.put(req, key, value)
    end)
  end

  defp append_finch_hooks(req, nil), do: req

  defp append_finch_hooks(%Request{on_finch_request: existing} = req, extra) do
    hooks = List.wrap(existing) ++ List.wrap(extra)
    %{req | on_finch_request: hooks}
  end

  defp merge_params(existing, extra) do
    existing_list = if is_map(existing), do: Map.to_list(existing), else: List.wrap(existing)
    extra_list = if is_map(extra), do: Map.to_list(extra), else: List.wrap(extra)
    existing_list ++ extra_list
  end

  defp prepare_static_request(%Request{} = request, mode) do
    with {:ok, authed} <- apply_auth_option(request) do
      authed
      |> maybe_apply_compressed_header(mode)
      |> encode_request_body(mode)
    end
  end

  defp apply_auth_option(%Request{options: options} = request) do
    case Map.get(options, :auth) do
      nil ->
        {:ok, request}

      false ->
        {:ok, request}

      {:bearer, token} when is_binary(token) ->
        {:ok, Request.put_new_header(request, "authorization", "Bearer " <> token)}

      header_value when is_binary(header_value) ->
        {:ok, Request.put_new_header(request, "authorization", header_value)}

      other ->
        {:error, Parameter.exception(parameter: "Invalid :auth option: #{inspect(other)}")}
    end
  end

  defp maybe_apply_compressed_header(%Request{options: options} = request, :buffered) do
    if Map.get(options, :compressed, false) == true do
      Request.put_new_header(request, "accept-encoding", Response.supported_accept_encoding())
    else
      request
    end
  end

  defp maybe_apply_compressed_header(request, _mode), do: request

  defp encode_request_body(%Request{options: options} = request, mode) do
    cond do
      json_data = options[:json] -> encode_json_body(request, json_data, mode)
      form_data = options[:form] -> encode_urlencoded_body(request, form_data)
      multipart_data = options[:form_multipart] -> encode_multipart_body(request, multipart_data)
      true -> {:ok, Request.drop_options(request, [:json, :form, :form_multipart])}
    end
  end

  defp encode_json_body(request, json_data, mode) do
    case Jason.encode(json_data) do
      {:ok, encoded} ->
        updated =
          request
          |> Map.put(:body, encoded)
          |> Request.put_new_header("content-type", "application/json")
          |> maybe_put_json_accept(mode)
          |> Request.drop_options([:json, :form, :form_multipart])

        {:ok, updated}

      {:error, reason} ->
        {:error, wrap_request_error(reason, request.body)}
    end
  end

  defp maybe_put_json_accept(request, :buffered),
    do: Request.put_new_header(request, "accept", "application/json")

  defp maybe_put_json_accept(request, _mode), do: request

  defp encode_urlencoded_body(request, form_data) do
    case Multipart.encode_form(form_data) do
      {:ok, content_type, body, _length} ->
        updated =
          request
          |> Map.put(:body, body)
          |> Request.put_new_header("content-type", content_type)
          |> Request.drop_options([:json, :form, :form_multipart])

        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode_multipart_body(request, multipart_data) do
    case Multipart.encode(multipart_data) do
      {:ok, content_type, {:stream, _stream} = body, content_length} ->
        updated =
          request
          |> Map.put(:body, body)
          |> Request.put_new_header("content-type", content_type)
          |> maybe_put_content_length(content_length)
          |> Request.drop_options([:json, :form, :form_multipart])

        {:ok, updated}

      {:ok, content_type, body, _content_length} ->
        updated =
          request
          |> Map.put(:body, body)
          |> Request.put_new_header("content-type", content_type)
          |> Request.drop_options([:json, :form, :form_multipart])

        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_content_length(request, len) when is_integer(len) do
    Request.put_new_header(request, "content-length", Integer.to_string(len))
  end

  defp maybe_put_content_length(request, _other), do: request

  defp run_buffered_with_budget(%Request{options: options}, fun) do
    case Map.get(options, :deadline) do
      nil -> run_with_total_timeout(options, fun)
      deadline -> run_against_deadline(deadline, fun)
    end
  end

  defp run_against_deadline(:infinity, fun), do: fun.(:infinity)

  defp run_against_deadline(deadline, fun) do
    case TimeoutBudget.remaining(deadline) do
      0 -> {:error, TimeoutBudget.error(:total, Map.get(deadline, :timeout, 0))}
      _remaining -> fun.(deadline)
    end
  end

  defp run_with_total_timeout(options, fun) do
    case resolve_total_timeout_deadline(options) do
      {:ok, :infinity} ->
        fun.(:infinity)

      {:ok, deadline} ->
        on_timeout =
          case Map.get(options, :telemetry_context) do
            nil -> nil
            telemetry_ctx -> fn err -> Telemetry.exception_request(telemetry_ctx, err) end
          end

        TimeoutBudget.run(deadline, fun, on_timeout: on_timeout)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_stream_deadline(options) do
    case Map.get(options, :deadline) do
      nil -> resolve_total_timeout_deadline(options)
      deadline -> {:ok, deadline}
    end
  end

  defp resolve_total_timeout_deadline(options) do
    case Map.get(options, :total_timeout) do
      nil ->
        {:ok, :infinity}

      :infinity ->
        {:ok, :infinity}

      timeout when is_integer(timeout) and timeout <= 0 ->
        {:error, TimeoutBudget.error(:total, timeout)}

      timeout when is_integer(timeout) ->
        {:ok, TimeoutBudget.deadline(total_timeout: timeout)}

      other ->
        {:error, Parameter.exception(parameter: "Invalid :total_timeout: #{inspect(other)}")}
    end
  end

  defp build_ctx(mode, %Request{options: options}, deadline, prebuilt_first_attempt \\ nil) do
    default_policy = if mode == :stream, do: :stream, else: :buffered
    policy = Map.get(options, :retry, default_policy)

    %{
      mode: mode,
      policy: policy,
      max_retries: Map.get(options, :max_retries, RetryPolicy.default_max_retries()),
      retry_statuses: Map.get(options, :retry_statuses),
      retry_delay: Map.get(options, :retry_delay),
      on_retry: Map.get(options, :on_retry),
      telemetry_context: Map.get(options, :telemetry_context),
      deadline: deadline,
      total_timeout: Map.get(options, :total_timeout) || deadline_timeout(deadline),
      prebuilt_first_attempt: prebuilt_first_attempt
    }
  end

  defp deadline_timeout(%{timeout: timeout}), do: timeout
  defp deadline_timeout(_other), do: nil

  defp execute_buffered_with_redirects(request, ctx, redirect_count) do
    case execute_buffered_retry_loop(request, ctx, 0) do
      {:ok, %Response{} = response} ->
        maybe_follow_redirect(request, response, ctx, redirect_count)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_follow_redirect(request, response, ctx, redirect_count) do
    case check_redirect(request, response, redirect_count) do
      :none ->
        finalize_buffered_response(request, response)

      {:redirect, next_request} ->
        execute_buffered_with_redirects(next_request, ctx, redirect_count + 1)

      {:error, {:too_many_redirects, max_redirects}} ->
        {:error,
         RequestError.exception(
           reason: "Too many redirects (max #{max_redirects})",
           status: response.status,
           headers: response.headers,
           response_body: response.body,
           request_body: Pool.normalize_error_request_body(request.body)
         )}

      {:error, reason} ->
        {:error, wrap_request_error(reason, request.body)}
    end
  end

  defp finalize_buffered_response(request, response) do
    with {:ok, decompressed} <- Response.decompress(response, request.options),
         {:ok, decoded} <- Response.decode_body(decompressed, request.options) do
      if decoded.status in 200..299 do
        case Request.run_post_decode(request, decoded) do
          {:ok, final_response} -> {:ok, final_response}
          {:error, reason} -> {:error, wrap_request_error(reason, request.body)}
        end
      else
        {:ok, decoded}
      end
    end
  end

  defp execute_buffered_retry_loop(request, ctx, attempt) do
    started_at = System.monotonic_time()

    case Request.run_before_attempt(request) do
      {:ok, attempt_req} ->
        outcome = dispatch_buffered(attempt_req, ctx)
        duration = System.monotonic_time() - started_at

        handle_buffered_outcome(request, attempt_req, outcome, ctx, attempt, duration)

      {:error, reason} ->
        {:error, wrap_request_error(reason, request.body)}
    end
  end

  defp handle_buffered_outcome(base_req, attempt_req, outcome, ctx, attempt, duration) do
    case outcome do
      {:ok, %Response{} = response} ->
        if redirect_candidate?(attempt_req, response) do
          outcome
        else
          maybe_retry_buffered(base_req, attempt_req, response, nil, ctx, attempt, duration)
        end

      {:error, reason} ->
        maybe_retry_buffered(base_req, attempt_req, nil, reason, ctx, attempt, duration)
    end
  end

  defp maybe_retry_buffered(base_req, attempt_req, response, error, ctx, attempt, duration) do
    status = response && response.status

    case maybe_schedule_retry(ctx, attempt_req, response, error, attempt, duration, status) do
      {:retry, delay} ->
        if delay > 0, do: Process.sleep(delay)
        execute_buffered_retry_loop(base_req, ctx, attempt + 1)

      :halt ->
        halt_buffered(response, error, ctx)
    end
  end

  defp halt_buffered(%Response{} = response, _error, _ctx), do: {:ok, response}

  defp halt_buffered(nil, error, ctx) do
    {:error, normalize_deadline_timeout(error, ctx)}
  end

  defp dispatch_buffered(%Request{options: options} = request, ctx) do
    case check_deadline_before_dispatch(ctx) do
      :ok ->
        case Map.get(options, :adapter) do
          nil ->
            execute_finch_buffered(request)

          {module, arg} when is_atom(module) ->
            if Code.ensure_loaded?(module) and function_exported?(module, :request, 2) do
              normalize_buffered_adapter_result(module.request(request, arg), request.body)
            else
              {:error, Parameter.exception(parameter: ":adapter module must implement request/2")}
            end

          fun when is_function(fun, 1) ->
            normalize_buffered_adapter_result(fun.(request), request.body)

          _other ->
            {:error,
             Parameter.exception(
               parameter:
                 "Invalid :adapter option. Expected a function of arity 1 or a {module, argument} pair"
             )}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_buffered_adapter_result({:ok, %Response{} = response}, _body) do
    {:ok, response}
  end

  defp normalize_buffered_adapter_result({:ok, other}, _body)
       when is_map(other) or is_list(other) do
    {:ok, Response.new(other)}
  end

  defp normalize_buffered_adapter_result(%Response{} = response, _body), do: {:ok, response}

  defp normalize_buffered_adapter_result({:error, reason}, body) do
    {:error, wrap_request_error(reason, body)}
  end

  defp normalize_buffered_adapter_result(_, _) do
    {:error,
     Parameter.exception(
       parameter: "Invalid :adapter result. Return {:ok, response} or {:error, reason}"
     )}
  end

  defp execute_finch_buffered(request) do
    case build_and_prepare_finch_request(request, :infinity) do
      {:ok, finch_name, finch_request_opts, finch_req, pool_opts} ->
        Pool.with_nimble_pool_rescue(request.body, fn ->
          do_finch_buffered(finch_name, finch_req, finch_request_opts, pool_opts, request.body)
        end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_finch_buffered(finch_name, finch_req, finch_request_opts, nil, request_body) do
    case Finch.request(finch_req, finch_name, finch_request_opts) do
      {:ok, %Finch.Response{} = finch_resp} -> {:ok, Response.new(finch_resp)}
      {:error, reason} -> {:error, wrap_request_error(reason, request_body)}
    end
  end

  defp do_finch_buffered(finch_name, finch_req, finch_request_opts, pool_opts, request_body) do
    with :ok <- Pool.ensure_pool(finch_name, finch_req, pool_opts),
         stream_opts = Keyword.put(finch_request_opts, :start_pool?, false),
         {:ok, {status, headers, body_chunks, trailers}} <-
           Finch.stream_while(
             finch_req,
             finch_name,
             {nil, [], [], []},
             &accumulate_finch_response/2,
             stream_opts
           ) do
      {:ok,
       Response.new(%Finch.Response{
         status: status || 200,
         headers: headers,
         body: body_chunks |> Enum.reverse() |> IO.iodata_to_binary(),
         trailers: trailers
       })}
    else
      {:error, reason, _acc} -> {:error, wrap_request_error(reason, request_body)}
      {:error, reason} -> {:error, wrap_request_error(reason, request_body)}
    end
  end

  defp accumulate_finch_response({:status, status}, {_old, headers, body, trailers}) do
    {:cont, {status, headers, body, trailers}}
  end

  defp accumulate_finch_response({:headers, more}, {status, headers, body, trailers}) do
    {:cont, {status, headers ++ more, body, trailers}}
  end

  defp accumulate_finch_response({:data, chunk}, {status, headers, body, trailers}) do
    {:cont, {status, headers, [chunk | body], trailers}}
  end

  defp accumulate_finch_response({:trailers, more}, {status, headers, body, trailers}) do
    {:cont, {status, headers, body, trailers ++ more}}
  end

  defp execute_stream_retry_loop(request, acc, fun, ctx, attempt) do
    started_at = System.monotonic_time()

    case resolve_stream_attempt(request, ctx, attempt) do
      {:ok, attempt_req, prebuilt_finch_req} ->
        outcome = dispatch_stream(attempt_req, prebuilt_finch_req, acc, fun, ctx)
        duration = System.monotonic_time() - started_at

        handle_stream_outcome(request, attempt_req, outcome, acc, fun, ctx, attempt, duration)

      {:error, reason} ->
        {:error, wrap_request_error(reason, request.body)}
    end
  end

  defp resolve_stream_attempt(
         _request,
         %{
           prebuilt_first_attempt: %{
             first_attempt: attempt,
             finch_request: finch,
             pool_options: pool
           }
         },
         0
       ) do
    {:ok, attempt, {finch, pool}}
  end

  defp resolve_stream_attempt(request, _ctx, _attempt) do
    case Request.run_before_attempt(request) do
      {:ok, attempt_req} -> {:ok, attempt_req, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp handle_stream_outcome(_base, _attempt, {:ok, final_acc}, _acc, _fun, _ctx, _att, _dur) do
    {:ok, final_acc}
  end

  defp handle_stream_outcome(
         base_req,
         attempt_req,
         {:http_error, status, headers, body},
         acc,
         fun,
         ctx,
         attempt,
         duration
       ) do
    synthetic_resp = %Response{status: status, headers: headers, body: body}

    case maybe_schedule_retry(ctx, attempt_req, synthetic_resp, nil, attempt, duration, status) do
      {:retry, delay} ->
        if delay > 0, do: Process.sleep(delay)
        execute_stream_retry_loop(base_req, acc, fun, ctx, attempt + 1)

      :halt ->
        events =
          if headers == [] do
            [{:status, status}]
          else
            [{:status, status}, {:headers, headers}]
          end

        _ = Enum.reduce(events, acc, fun)

        {:error,
         HTTPErrorMapping.from_response(
           :stream,
           status,
           headers,
           body,
           use_body_as_reason?: true
         )}
    end
  end

  defp handle_stream_outcome(
         base_req,
         attempt_req,
         {:transport_error, reason, data_received?, status},
         acc,
         fun,
         ctx,
         attempt,
         duration
       ) do
    if data_received? do
      {:error, wrap_request_error(normalize_deadline_timeout(reason, ctx), attempt_req.body)}
    else
      case maybe_schedule_retry(ctx, attempt_req, nil, reason, attempt, duration, status) do
        {:retry, delay} ->
          if delay > 0, do: Process.sleep(delay)
          execute_stream_retry_loop(base_req, acc, fun, ctx, attempt + 1)

        :halt ->
          {:error, wrap_request_error(normalize_deadline_timeout(reason, ctx), attempt_req.body)}
      end
    end
  end

  defp dispatch_stream(%Request{options: options} = request, prebuilt_finch_req, acc, fun, ctx) do
    case check_deadline_before_dispatch(ctx) do
      :ok ->
        state = %{
          mode: :pending,
          user_acc: acc,
          user_fun: fun,
          status: nil,
          headers: [],
          body_chunks: [],
          data_received?: false
        }

        case Map.get(options, :adapter) do
          nil ->
            execute_finch_stream(request, prebuilt_finch_req, state, ctx.deadline)

          {module, arg} when is_atom(module) ->
            if Code.ensure_loaded?(module) and function_exported?(module, :stream, 4) do
              module.stream(request, arg, state, &stream_event_reducer/2)
              |> finalize_stream_result()
            else
              {:transport_error,
               Parameter.exception(parameter: ":adapter module must implement stream/4"), false,
               nil}
            end

          fun when is_function(fun, 3) ->
            fun.(request, state, &stream_event_reducer/2)
            |> finalize_stream_result()

          _other ->
            {:transport_error,
             Parameter.exception(
               parameter:
                 "Invalid :adapter option. Expected a function of arity 3 or a {module, argument} pair"
             ), false, nil}
        end

      {:error, reason} ->
        {:transport_error, reason, false, nil}
    end
  end

  defp execute_finch_stream(request, prebuilt_finch_req, init_state, deadline) do
    prepared =
      case prebuilt_finch_req do
        {%Finch.Request{} = finch_req, pool_opts} ->
          prepare_prebuilt_finch_request(finch_req, pool_opts, request, deadline)

        nil ->
          build_and_prepare_finch_request(request, deadline)
      end

    case prepared do
      {:ok, finch_name, finch_request_opts, finch_req, pool_opts} ->
        Pool.with_nimble_pool_rescue(request.body, fn ->
          do_finch_stream(finch_name, finch_req, finch_request_opts, pool_opts, init_state)
        end)
        |> normalize_finch_stream_result()

      {:error, reason} ->
        {:transport_error, reason, false, nil}
    end
  end

  defp do_finch_stream(finch_name, finch_req, finch_request_opts, nil, init_state) do
    Finch.stream(finch_req, finch_name, init_state, &stream_event_reducer/2, finch_request_opts)
  end

  defp do_finch_stream(finch_name, finch_req, finch_request_opts, pool_opts, init_state) do
    case Pool.ensure_pool(finch_name, finch_req, pool_opts) do
      :ok ->
        stream_opts = Keyword.put(finch_request_opts, :start_pool?, false)
        Finch.stream(finch_req, finch_name, init_state, &stream_event_reducer/2, stream_opts)

      {:error, reason} ->
        {:error, reason, init_state}
    end
  end

  defp normalize_finch_stream_result({:error, reason}),
    do: {:transport_error, reason, false, nil}

  defp normalize_finch_stream_result(other), do: finalize_stream_result(other)

  defp stream_event_reducer({:status, status}, state) when status >= 400 do
    %{state | mode: :error_buffer, status: status}
  end

  defp stream_event_reducer({:status, status}, state) do
    next_acc = state.user_fun.({:status, status}, state.user_acc)
    %{state | mode: :pass_through, status: status, user_acc: next_acc}
  end

  defp stream_event_reducer({:headers, headers}, %{mode: :error_buffer} = state) do
    %{state | headers: state.headers ++ Request.normalize_headers(headers)}
  end

  defp stream_event_reducer({:headers, headers}, state) do
    normalized = Request.normalize_headers(headers)
    next_acc = state.user_fun.({:headers, normalized}, state.user_acc)
    %{state | headers: state.headers ++ normalized, user_acc: next_acc}
  end

  defp stream_event_reducer({:data, chunk}, %{mode: :error_buffer} = state) do
    %{state | body_chunks: [chunk | state.body_chunks]}
  end

  defp stream_event_reducer({:data, chunk}, state) do
    next_acc = state.user_fun.({:data, chunk}, state.user_acc)
    %{state | user_acc: next_acc, data_received?: true}
  end

  defp stream_event_reducer({:trailers, _trailers}, %{mode: :error_buffer} = state), do: state

  defp stream_event_reducer({:trailers, trailers}, state) do
    normalized = Request.normalize_headers(trailers)
    next_acc = state.user_fun.({:trailers, normalized}, state.user_acc)
    %{state | user_acc: next_acc}
  end

  defp stream_event_reducer(:done, %{mode: :error_buffer} = state), do: state

  defp stream_event_reducer(:done, state) do
    %{state | user_acc: state.user_fun.(:done, state.user_acc)}
  end

  defp finalize_stream_result({:ok, %{mode: :error_buffer} = state}) do
    buffered_http_error(state)
  end

  defp finalize_stream_result({:ok, %{user_acc: acc}}), do: {:ok, acc}

  defp finalize_stream_result({:error, _reason, %{mode: :error_buffer} = state}),
    do: buffered_http_error(state)

  defp finalize_stream_result({:error, reason, %{data_received?: received?, status: status}}) do
    {:transport_error, reason, received?, status}
  end

  defp finalize_stream_result({:error, reason}), do: {:transport_error, reason, false, nil}

  defp finalize_stream_result(_) do
    {:transport_error,
     Parameter.exception(
       parameter: "Invalid :adapter result. Return {:ok, state} or {:error, reason, state}"
     ), false, nil}
  end

  defp buffered_http_error(state) do
    body = state.body_chunks |> Enum.reverse() |> IO.iodata_to_binary()
    {:http_error, state.status, state.headers, body}
  end

  defp prepare_prebuilt_finch_request(
         %Finch.Request{} = finch_req,
         pool_opts,
         %Request{} = request,
         deadline
       ) do
    {finch_name, base_finch_opts, _build_opts} = Pool.resolve_finch_options(request.options, [])

    with {:ok, finch_request_opts} <-
           clamp_finch_timeouts(base_finch_opts, request.options, deadline) do
      {:ok, finch_name, finch_request_opts, finch_req, pool_opts}
    end
  end

  defp build_and_prepare_finch_request(%Request{} = request, deadline, opts \\ []) do
    {finch_name, base_finch_opts, build_opts} = Pool.resolve_finch_options(request.options, [])

    with {:ok, finch_request_opts} <-
           clamp_finch_timeouts(base_finch_opts, request.options, deadline),
         finch_req = build_finch_request(request, build_opts),
         {:ok, hooked_finch_req} <- apply_finch_request_hooks(finch_req, request) do
      finalize_finch_pool_request(hooked_finch_req, request, finch_name, finch_request_opts, opts)
    end
  end

  @doc false
  @spec stream_template(Request.t()) :: {:ok, Finch.Request.t()} | {:error, term()}
  def stream_template(request) do
    with {:ok, base} <- prepare_static_request(request, :stream) do
      {_, _, build_opts} = Pool.resolve_finch_options(base.options, [])
      {:ok, build_finch_request(base, build_opts)}
    end
  end

  defp build_finch_request(request, build_opts) do
    uri = Request.build_uri(request)
    body = normalize_finch_body(request.body)

    Finch.build(request.method, URI.to_string(uri), request.headers, body, build_opts)
    |> restore_finch_metadata(request.private)
  end

  defp restore_finch_metadata(finch, %{finch_metadata: metadata}),
    do: Map.merge(finch, Map.take(metadata, [:private, :unix_socket, :pool_tag]))

  defp restore_finch_metadata(finch, _), do: finch

  defp finalize_finch_pool_request(finch_req, request, finch_name, finch_request_opts, opts) do
    if Keyword.get(opts, :skip_pool?, false) do
      {:ok, finch_name, finch_request_opts, finch_req, nil}
    else
      case Pool.prepare_request(finch_req, request.options, finch_name) do
        {:ok, prepared_finch_req, pool_opts} ->
          {:ok, finch_name, finch_request_opts, prepared_finch_req, pool_opts}

        {:error, {:http2_body_too_large, body_size, protocols} = raw_error} ->
          if Keyword.get(opts, :raw_http2_error?, false) do
            {:error, raw_error}
          else
            {:error, Pool.http2_body_size_error(body_size, protocols, request.body)}
          end
      end
    end
  end

  defp apply_finch_request_hooks(%Finch.Request{} = finch_req, %Request{} = request) do
    with {:ok, after_global} <- apply_global_finch_adapter(finch_req),
         {:ok, after_struct} <-
           apply_on_finch_callbacks(after_global, request.on_finch_request) do
      apply_on_finch_callbacks(after_struct, Map.get(request.options, :on_finch_request))
    end
  end

  defp apply_global_finch_adapter(finch_req) do
    case Application.get_env(:req_llm, :finch_request_adapter) do
      nil ->
        {:ok, finch_req}

      adapter when is_atom(adapter) ->
        ensure_finch_request(adapter.call(finch_req), "finch_request_adapter")
    end
  end

  defp apply_on_finch_callbacks(finch_req, nil), do: {:ok, finch_req}

  defp apply_on_finch_callbacks(finch_req, hooks) when is_list(hooks) do
    Enum.reduce_while(hooks, {:ok, finch_req}, fn hook, {:ok, current} ->
      case apply_on_finch_callbacks(current, hook) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp apply_on_finch_callbacks(finch_req, hook) when is_function(hook, 1) do
    ensure_finch_request(hook.(finch_req), "on_finch_request")
  end

  defp apply_on_finch_callbacks(_finch_req, other) do
    {:error, Parameter.exception(parameter: "Invalid on_finch_request: #{inspect(other)}")}
  end

  defp ensure_finch_request(%Finch.Request{} = updated, _source), do: {:ok, updated}

  defp ensure_finch_request(other, source) do
    {:error,
     Parameter.exception(
       parameter: "#{source} must return %Finch.Request{}, got: #{inspect(other)}"
     )}
  end

  defp normalize_finch_body(nil), do: nil
  defp normalize_finch_body(body) when is_binary(body) or is_list(body), do: body
  defp normalize_finch_body({:stream, _} = stream_tuple), do: stream_tuple
  defp normalize_finch_body(stream), do: {:stream, stream}

  defp check_deadline_before_dispatch(%{deadline: :infinity}), do: :ok

  defp check_deadline_before_dispatch(%{deadline: deadline, total_timeout: total_timeout}) do
    case TimeoutBudget.remaining(deadline) do
      remaining when remaining > 0 -> :ok
      0 -> {:error, TimeoutBudget.error(:total, total_timeout)}
    end
  end

  defp clamp_finch_timeouts(finch_request_opts, _options, :infinity),
    do: {:ok, finch_request_opts}

  defp clamp_finch_timeouts(finch_request_opts, options, deadline) do
    case TimeoutBudget.remaining(deadline) do
      remaining when remaining <= 0 ->
        timeout = Map.get(options, :total_timeout) || deadline_timeout(deadline)
        {:error, TimeoutBudget.error(:total, timeout)}

      remaining ->
        clamped =
          Enum.map(finch_request_opts, fn
            {key, :infinity} when key in [:receive_timeout, :pool_timeout, :request_timeout] ->
              {key, remaining}

            {key, val}
            when key in [:receive_timeout, :pool_timeout, :request_timeout] and is_integer(val) ->
              {key, min(val, remaining)}

            entry ->
              entry
          end)

        {:ok, clamped}
    end
  end

  defp normalize_deadline_timeout(error, %{deadline: :infinity}), do: error

  defp normalize_deadline_timeout(error, %{deadline: deadline, total_timeout: total_timeout}) do
    if RetryPolicy.extract_transport_reason(error) == :timeout and
         TimeoutBudget.remaining(deadline) == 0 do
      TimeoutBudget.error(:total, total_timeout)
    else
      error
    end
  end

  defp maybe_schedule_retry(ctx, request, response, error, attempt, duration, http_status) do
    if is_integer(ctx.max_retries) and RetryPolicy.within_budget?(attempt, ctx.max_retries) do
      case evaluate_retry_decision(ctx, request, response, error, attempt) do
        {:retry, delay} ->
          if deadline_allows_delay?(ctx.deadline, delay) do
            retry_event =
              Telemetry.retry_event(attempt, ctx.max_retries, delay, duration, http_status)

            Telemetry.retry_request(ctx.telemetry_context, retry_event)
            if is_function(ctx.on_retry, 1), do: ctx.on_retry.(retry_event)
            {:retry, delay}
          else
            :halt
          end

        :halt ->
          :halt
      end
    else
      :halt
    end
  end

  defp deadline_allows_delay?(:infinity, _delay), do: true

  defp deadline_allows_delay?(deadline, delay) do
    remaining = TimeoutBudget.remaining(deadline)
    remaining > 0 and delay < remaining
  end

  defp evaluate_retry_decision(ctx, request, response, error, attempt) do
    target = response || error

    case ctx.policy do
      false ->
        :halt

      fun when is_function(fun, 2) ->
        resolve_custom_retry(fun.(request, target), ctx, response, error, attempt)

      fun when is_function(fun, 1) ->
        resolve_custom_retry(fun.(target), ctx, response, error, attempt)

      :safe_transient ->
        if safe_http_method?(request.method) do
          delegate_retry_policy(:buffered, ctx, request, response, error, attempt)
        else
          :halt
        end

      policy when policy in [:buffered, :transient, :stream, :codex] ->
        source = if policy == :transient, do: ctx.mode, else: policy
        delegate_retry_policy(source, ctx, request, response, error, attempt)

      _other ->
        :halt
    end
  end

  defp delegate_retry_policy(source, ctx, request, response, error, attempt) do
    target = response || error
    headers = if response, do: response, else: nil

    decide_opts =
      [max_retries: ctx.max_retries, request: request]
      |> maybe_put_kw(:retry_statuses, ctx.retry_statuses)

    case RetryPolicy.decide(source, attempt, target, headers, decide_opts) do
      {:retry, policy_delay} ->
        {:retry, override_retry_delay(ctx.retry_delay, attempt, policy_delay)}

      :halt ->
        :halt
    end
  end

  defp resolve_custom_retry(true, ctx, response, error, attempt) do
    base_delay = RetryPolicy.default_delay(ctx.mode, attempt, response, error)
    {:retry, override_retry_delay(ctx.retry_delay, attempt, base_delay)}
  end

  defp resolve_custom_retry({:delay, delay}, _ctx, _response, _error, _attempt)
       when is_integer(delay) and delay >= 0 do
    {:retry, delay}
  end

  defp resolve_custom_retry(_other, _ctx, _response, _error, _attempt), do: :halt

  defp override_retry_delay(delay, _attempt, _default) when is_integer(delay) and delay >= 0,
    do: delay

  defp override_retry_delay(fun, attempt, _default) when is_function(fun, 1),
    do: max(0, fun.(attempt))

  defp override_retry_delay(_nil, _attempt, default), do: default

  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, key, value), do: Keyword.put(opts, key, value)

  defp safe_http_method?(method) when method in [:get, :head, :options], do: true

  defp safe_http_method?(method) when is_binary(method) do
    String.downcase(method) in ["get", "head", "options"]
  end

  defp safe_http_method?(_other), do: false

  defp redirect_candidate?(request, %Response{status: status, headers: headers}) do
    Map.get(request.options, :redirect, false) == true and
      status in @redirect_statuses and
      Request.get_header(headers, "location") not in [nil, ""]
  end

  defp check_redirect(request, %Response{status: status, headers: headers}, redirect_count) do
    if redirect_candidate?(request, %Response{status: status, headers: headers}) do
      max_redirects = Map.get(request.options, :max_redirects, @default_max_redirects)

      if redirect_count >= max_redirects do
        {:error, {:too_many_redirects, max_redirects}}
      else
        build_redirect_request(request, status, Request.get_header(headers, "location"))
      end
    else
      :none
    end
  end

  defp build_redirect_request(request, status, location) do
    current_uri = Request.build_uri(request)

    case resolve_redirect_uri(current_uri, location) do
      {:ok, target_uri} ->
        same_origin? = same_origin?(current_uri, target_uri)
        sanitized_uri = sanitize_redirect_uri(target_uri, same_origin?)
        {next_method, next_body, strip_body_headers?} = redirect_method_and_body(request, status)

        next_options =
          if same_origin?,
            do: request.options,
            else: Map.drop(request.options, [:auth, :on_finch_request])

        next_req =
          %{
            request
            | method: next_method,
              url: sanitized_uri,
              base_url: nil,
              params: [],
              body: next_body,
              before_attempt: if(same_origin?, do: request.before_attempt, else: nil),
              on_finch_request: if(same_origin?, do: request.on_finch_request, else: nil),
              options: next_options
          }
          |> Request.delete_header("host")
          |> maybe_strip_body_headers(strip_body_headers?)
          |> maybe_strip_cross_origin_headers(same_origin?)

        {:redirect, next_req}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_redirect_uri(current_uri, location) do
    case URI.new(location) do
      {:ok, parsed} ->
        merged = URI.merge(current_uri, parsed)

        if merged.scheme in ["http", "https"] and is_binary(merged.host) and merged.host != "" do
          {:ok, merged}
        else
          {:error, Parameter.exception(parameter: "Unsupported redirect location: #{location}")}
        end

      {:error, _part} ->
        {:error, Parameter.exception(parameter: "Invalid redirect location: #{location}")}
    end
  end

  defp same_origin?(%URI{} = a, %URI{} = b) do
    normalize_lower(a.scheme) == normalize_lower(b.scheme) and
      normalize_lower(a.host) == normalize_lower(b.host) and
      effective_port(a) == effective_port(b)
  end

  defp normalize_lower(nil), do: nil
  defp normalize_lower(value), do: String.downcase(value)

  defp effective_port(%URI{port: port}) when is_integer(port), do: port
  defp effective_port(%URI{scheme: scheme}) when scheme in ["https", "HTTPS"], do: 443
  defp effective_port(%URI{scheme: scheme}) when scheme in ["http", "HTTP"], do: 80
  defp effective_port(_uri), do: nil

  defp sanitize_redirect_uri(uri, true), do: uri
  defp sanitize_redirect_uri(%URI{query: nil} = uri, false), do: %{uri | userinfo: nil}

  defp sanitize_redirect_uri(%URI{query: query} = uri, false) do
    filtered_query =
      query
      |> URI.query_decoder()
      |> Enum.reject(fn {key, _val} -> String.downcase(key) in @sensitive_redirect_params end)
      |> case do
        [] -> nil
        pairs -> URI.encode_query(pairs)
      end

    %{uri | userinfo: nil, query: filtered_query}
  end

  defp redirect_method_and_body(%Request{method: method, body: body}, 303) do
    if method in [:get, :head, "get", "head", "GET", "HEAD"] do
      {method, body, false}
    else
      {:get, nil, true}
    end
  end

  defp redirect_method_and_body(%Request{method: method, body: body}, status)
       when status in [301, 302] do
    if method in [:post, "post", "POST"], do: {:get, nil, true}, else: {method, body, false}
  end

  defp redirect_method_and_body(%Request{method: method, body: body}, _status) do
    {method, body, false}
  end

  defp maybe_strip_body_headers(req, false), do: req

  defp maybe_strip_body_headers(req, true) do
    Enum.reduce(
      ["content-type", "content-length", "transfer-encoding", "content-encoding"],
      req,
      &Request.delete_header(&2, &1)
    )
  end

  defp maybe_strip_cross_origin_headers(req, true), do: req

  defp maybe_strip_cross_origin_headers(req, false) do
    Enum.reduce(Request.sensitive_header_names(), req, &Request.delete_header(&2, &1))
  end

  defp wrap_request_error(reason, request_body) do
    if is_exception(reason) do
      reason
    else
      message = if is_binary(reason), do: reason, else: inspect(reason)

      RequestError.exception(
        reason: message,
        request_body: Pool.normalize_error_request_body(request_body),
        cause: reason
      )
    end
  end
end

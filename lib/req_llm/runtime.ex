defmodule ReqLLM.Runtime do
  @moduledoc false

  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.RequestPlan
  alias ReqLLM.Telemetry
  alias ReqLLM.TimeoutBudget
  alias ReqLLM.Usage.Pipeline

  @type result_policy :: (HTTPResponse.t() -> {:ok, term()} | {:error, term()})

  @doc """
  Executes a synchronous `:finch` plan using `ReqLLM.HTTP.Client`, `Telemetry`,
  `FixtureCapture`, `TimeoutBudget`, and optional `result_policy`.

  When `result_policy` is `nil`, decodes 2xx responses via the plan's provider
  `decode_response/2`, executes `request.post_decode` hooks before stopping
  telemetry, normalizes usage/cost via `Usage.Pipeline`, and maps non-2xx
  responses through `ReqLLM.HTTPErrorMapping`.
  """
  @spec execute(RequestPlan.t(), term(), TimeoutBudget.deadline(), result_policy() | nil) ::
          {:ok, term()} | {:error, term()}
  def execute(%RequestPlan{transport: :finch} = plan, input, deadline, result_policy \\ nil)
      when is_nil(result_policy) or is_function(result_policy, 1) do
    case prepare(plan, input) do
      {:ok, request} -> execute_prepared(request, deadline, result_policy)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Prepares a synchronous `:finch` `ReqLLM.HTTP.Request` without executing it.
  """
  @spec prepare(RequestPlan.t(), term()) :: {:ok, Request.t()} | {:error, term()}
  def prepare(%RequestPlan{transport: :finch} = plan, input) do
    plan = with_execution(plan)

    case Adapter.prepare_request(
           plan.execution.provider_module,
           plan.operation,
           plan.model,
           input,
           plan.options
         ) do
      {:ok, %Request{} = request} ->
        telemetry_opts = telemetry_opts(request, plan, input)

        prepared =
          request
          |> ensure_plan_private(plan)
          |> Telemetry.attach_request(
            plan.model,
            telemetry_opts,
            operation: plan.operation,
            mode: :sync,
            transport: :finch
          )
          |> attach_input_summary(plan.operation, input)
          |> FixtureCapture.attach_fixture(plan.model, plan.options)

        {:ok, prepared}

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @spec execute_stream(RequestPlan.t(), ReqLLM.Context.t()) ::
          {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  def execute_stream(%RequestPlan{transport: transport} = plan, %ReqLLM.Context{} = context)
      when transport in [:finch, :websocket, :in_process] do
    plan
    |> with_execution()
    |> ReqLLM.Streaming.start_planned_stream(context)
  end

  @doc """
  Executes a prepared `ReqLLM.HTTP.Request` with `TimeoutBudget`, `Telemetry`,
  buffered fixture replay/capture, provider decoding, `post_decode` hooks, and
  `Usage.Pipeline` cost normalization.
  """
  @spec execute_prepared(Request.t(), TimeoutBudget.deadline(), result_policy() | nil) ::
          {:ok, term()} | {:error, term()}
  def execute_prepared(%Request{} = request, deadline, result_policy \\ nil)
      when is_nil(result_policy) or is_function(result_policy, 1) do
    tracked_request = ensure_telemetry_started(request)
    telemetry_ctx = Telemetry.request_context(tracked_request)

    case execute_or_replay(tracked_request, deadline) do
      {:ok, active_request, %HTTPResponse{} = http_response, _replayed?} ->
        handle_http_response(
          active_request,
          http_response,
          telemetry_ctx,
          result_policy
        )

      {:error, error} ->
        mapped = map_runtime_exception(error, tracked_request)
        if telemetry_ctx, do: Telemetry.exception_request(telemetry_ctx, mapped)
        {:error, mapped}
    end
  end

  defp with_execution(%RequestPlan{execution: nil} = plan) do
    %{plan | execution: Adapter.plan_execution(plan)}
  end

  defp with_execution(%RequestPlan{} = plan), do: plan

  defp ensure_plan_private(%Request{} = request, %RequestPlan{} = plan) do
    existing_pricing =
      Request.get_private(request, :req_llm_pricing_context) ||
        Keyword.get(plan.options, :pricing_context)

    request
    |> put_private_if_nil(:model, plan.model)
    |> put_private_if_nil(:req_llm_model, plan.model)
    |> put_private_if_nil(:operation, plan.operation)
    |> put_private_if_nil(:provider_mod, plan.execution.provider_module)
    |> put_private_if_nil(:fixture, Keyword.get(plan.options, :fixture))
    |> Request.put_private(:req_llm_pricing_context, existing_pricing)
  end

  defp put_private_if_nil(request, key, value) do
    if is_nil(Request.get_private(request, key)) and not is_nil(value) do
      Request.put_private(request, key, value)
    else
      request
    end
  end

  defp telemetry_opts(request, %RequestPlan{operation: :embedding, options: plan_opts}, input) do
    base = Request.get_private(request, :telemetry_original_opts) || plan_opts
    if is_list(base), do: Keyword.put_new(base, :text, input), else: base
  end

  defp telemetry_opts(request, %RequestPlan{options: plan_opts}, _input) do
    Request.get_private(request, :telemetry_original_opts) || plan_opts
  end

  defp attach_input_summary(request, :evaluate, %{questions: questions}) when is_map(questions) do
    Telemetry.put_evaluation_question_count(request, map_size(questions))
  end

  defp attach_input_summary(request, _operation, _input), do: request

  defp ensure_telemetry_started(request) do
    context = existing_or_new_telemetry_context(request)

    if context do
      started_ctx = Telemetry.start_request(context, request)

      request
      |> Telemetry.put_request_context(started_ctx)
      |> Request.put_option(:telemetry_context, started_ctx)
    else
      request
    end
  end

  defp existing_or_new_telemetry_context(request) do
    case Telemetry.request_context(request) do
      nil ->
        model =
          Request.get_private(request, :model) || Request.get_private(request, :req_llm_model)

        if match?(%LLMDB.Model{}, model) do
          opts = Request.get_private(request, :options) || []
          original_opts = Request.get_private(request, :telemetry_original_opts) || opts

          operation =
            Request.get_private(request, :operation) ||
              Request.get_option(request, :operation, :chat)

          attached =
            Telemetry.attach_request(
              request,
              model,
              original_opts,
              operation: operation,
              mode: :sync,
              transport: :finch
            )

          Telemetry.request_context(attached)
        else
          nil
        end

      context ->
        context
    end
  end

  defp execute_or_replay(request, deadline) do
    fixture_state =
      if is_nil(Request.get_option(request, :adapter)) do
        FixtureCapture.maybe_replay_buffered(request)
      else
        :no_fixture
      end

    case fixture_state do
      {:replay, replayed_request, %HTTPResponse{} = replayed_response} ->
        {:ok, replayed_request, replayed_response, true}

      {:live, live_request} ->
        run_live_request(live_request, deadline, true)

      :no_fixture ->
        run_live_request(request, deadline, false)
    end
  end

  defp run_live_request(request, deadline, live_fixture?) do
    transport_request = %{request | post_decode: nil}

    case TimeoutBudget.run(deadline, fn active_deadline ->
           Client.request(transport_request, deadline: active_deadline)
         end) do
      {:ok, %HTTPResponse{} = response} ->
        if live_fixture?, do: FixtureCapture.maybe_record_buffered(request, response)
        {:ok, request, response, false}

      {:error, exception} when live_fixture? ->
        case FixtureCapture.maybe_fallback_credential_error(request, exception) do
          {:replay, %HTTPResponse{} = fallback_response} ->
            replayed = Request.put_private(request, :llm_fixture_replay, true)
            {:ok, replayed, fallback_response, true}

          :no_fallback ->
            {:error, exception}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_http_response(
         request,
         %HTTPResponse{status: status} = http_response,
         telemetry_ctx,
         result_policy
       )
       when status not in 200..299 do
    operation =
      Request.get_private(request, :operation) || Request.get_option(request, :operation)

    provider_mod = Request.get_private(request, :provider_mod)

    cond do
      is_function(result_policy, 1) and
          (operation not in [:chat, :object] or is_nil(provider_mod)) ->
        finalize_with_result_policy(http_response, telemetry_ctx, result_policy)

      is_atom(provider_mod) and not is_nil(provider_mod) ->
        handle_provider_non_2xx(
          request,
          http_response,
          telemetry_ctx,
          result_policy,
          provider_mod
        )

      true ->
        request
        |> map_http_response_error(http_response)
        |> emit_non_2xx_error(telemetry_ctx)
    end
  end

  defp handle_http_response(request, http_response, telemetry_ctx, result_policy) do
    with {:ok, decoded} <- decode_provider_response(request, http_response),
         {:ok, validated} <- run_post_decode_hooks(request, decoded) do
      {final_result, final_response} =
        apply_usage_pipeline(request, http_response, validated)

      finalize_success_response(final_response, final_result, telemetry_ctx, result_policy)
    else
      {:error, error} ->
        error
        |> map_runtime_exception(request)
        |> emit_non_2xx_error(telemetry_ctx)
    end
  end

  defp finalize_success_response(http_response, final_result, telemetry_ctx, nil) do
    if telemetry_ctx, do: Telemetry.stop_request(telemetry_ctx, http_response)
    {:ok, final_result}
  end

  defp finalize_success_response(http_response, _final_result, telemetry_ctx, result_policy)
       when is_function(result_policy, 1) do
    finalize_with_result_policy(http_response, telemetry_ctx, result_policy)
  end

  defp finalize_with_result_policy(http_response, telemetry_ctx, result_policy) do
    updated_ctx =
      if telemetry_ctx do
        Telemetry.stop_request(telemetry_ctx, http_response, stop_telemetry_opts(http_response))
      else
        nil
      end

    response_with_ctx = maybe_put_response_context(http_response, updated_ctx)
    result_policy.(response_with_ctx)
  end

  defp stop_telemetry_opts(%HTTPResponse{status: status}) when status not in 200..299 do
    [finish_reason: :error]
  end

  defp stop_telemetry_opts(_http_response), do: []

  defp handle_provider_non_2xx(
         request,
         http_response,
         telemetry_ctx,
         result_policy,
         provider_mod
       ) do
    case provider_mod.decode_response(request, http_response) do
      {:error, error} ->
        error
        |> map_runtime_exception(request)
        |> emit_non_2xx_error(telemetry_ctx)

      _other when is_function(result_policy, 1) ->
        finalize_with_result_policy(http_response, telemetry_ctx, result_policy)

      _other ->
        request
        |> map_http_response_error(http_response)
        |> emit_non_2xx_error(telemetry_ctx)
    end
  end

  defp map_http_response_error(request, http_response) do
    %{request | body: resolve_request_body(request)}
    |> HTTPErrorMapping.from_http_response(http_response)
  end

  defp emit_non_2xx_error(error, telemetry_ctx) do
    if telemetry_ctx, do: Telemetry.exception_request(telemetry_ctx, error)
    {:error, error}
  end

  defp map_runtime_exception(%{class: :invalid} = error, _request), do: error

  defp map_runtime_exception(exception, request) when is_exception(exception) do
    HTTPErrorMapping.from_exception(exception, request_body: resolve_request_body(request))
  end

  defp map_runtime_exception(other, _request), do: other

  defp resolve_request_body(%Request{body: body}) when is_binary(body), do: body

  defp resolve_request_body(%Request{body: body}) when is_list(body) do
    IO.iodata_to_binary(body)
  end

  defp resolve_request_body(%Request{body: nil, options: options}) do
    case Map.get(options, :json) do
      json when is_map(json) or is_list(json) -> Jason.encode!(json)
      _other -> nil
    end
  end

  defp resolve_request_body(_request), do: nil

  defp maybe_put_response_context(http_response, nil), do: http_response

  defp maybe_put_response_context(http_response, telemetry_ctx) do
    Telemetry.put_response_context(http_response, telemetry_ctx)
  end

  defp decode_provider_response(request, http_response) do
    case Request.get_private(request, :provider_mod) do
      provider_mod when is_atom(provider_mod) and not is_nil(provider_mod) ->
        provider_mod.decode_response(request, http_response)

      _other ->
        {:ok, http_response.body}
    end
  end

  defp run_post_decode_hooks(%Request{post_decode: nil}, decoded), do: {:ok, decoded}

  defp run_post_decode_hooks(%Request{post_decode: hooks}, decoded) do
    hooks
    |> List.wrap()
    |> Enum.reduce_while({:ok, decoded}, fn hook, {:ok, current} ->
      case invoke_post_decode_hook(hook, current) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp invoke_post_decode_hook(hook, current) when is_function(hook, 1) do
    case hook.(current) do
      {:ok, updated} -> {:ok, updated}
      {:error, _reason} = error -> error
      %{__exception__: true} = exception -> {:error, exception}
      updated -> {:ok, updated}
    end
  end

  defp apply_usage_pipeline(request, http_response, decoded) do
    model = Request.get_private(request, :model) || Request.get_private(request, :req_llm_model)
    operation = Request.get_private(request, :operation) || :chat
    raw_body = http_response.body
    pricing_body = if match?(%ReqLLM.Response{}, decoded), do: decoded, else: raw_body

    with %LLMDB.Model{} <- model,
         {:ok, usage} <- extract_buffered_usage(decoded, raw_body, model, operation),
         base_ctx = Request.get_private(request, :req_llm_pricing_context),
         pricing_ctx =
           Pipeline.pricing_context(
             model,
             {:buffered, pricing_body},
             base_ctx,
             fn -> {Request.build_url(request), resolve_request_body(request)} end
           ),
         {:ok, cost_breakdown} <- Pipeline.cost(usage, model, pricing_ctx) do
      meta =
        Telemetry.buffered_token_usage(
          request,
          model,
          Pipeline.price(usage, cost_breakdown),
          usage
        )

      req_llm_data =
        http_response
        |> HTTPResponse.get_private(:req_llm, %{})
        |> put_usage_metadata(meta, cost_breakdown)

      updated_http = HTTPResponse.put_private(http_response, :req_llm, req_llm_data)

      updated_decoded =
        case decoded do
          %ReqLLM.Response{usage: response_usage} when is_map(response_usage) ->
            augmented = Pipeline.buffered_response_usage(response_usage, usage, cost_breakdown)
            %{decoded | usage: augmented}

          _other ->
            decoded
        end

      {updated_decoded, %{updated_http | body: updated_decoded}}
    else
      _other ->
        {decoded, %{http_response | body: decoded}}
    end
  end

  defp extract_buffered_usage(decoded, raw_body, model, operation) do
    case Pipeline.extract(decoded, model, operation) do
      {:ok, _usage} = ok -> ok
      :error when decoded != raw_body -> Pipeline.extract(raw_body, model, operation)
      :error -> :error
    end
  end

  defp put_usage_metadata(data, meta, %{cost: %{} = cost}) do
    Map.merge(data, %{usage: meta, cost: cost})
  end

  defp put_usage_metadata(data, meta, _cost_breakdown) do
    data
    |> Map.put(:usage, meta)
    |> Map.delete(:cost)
  end
end

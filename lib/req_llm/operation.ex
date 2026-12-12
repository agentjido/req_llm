defmodule ReqLLM.Operation do
  @moduledoc false

  alias ReqLLM.CallMetadata
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.ModelInput
  alias ReqLLM.ModelOperation
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Provider.Options
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime
  alias ReqLLM.TimeoutBudget

  @spec resolve(atom(), term(), term(), keyword(), keyword()) ::
          {:ok, RequestPlan.Input.t(), module()} | {:error, term()}
  def resolve(operation, model_spec, input, opts, config \\ []) do
    dispatch_opts = Keyword.get(config, :dispatch_opts, [])
    validate_model_op = Keyword.get(config, :validate_model)
    direct_model? = Keyword.get(config, :direct_model?, false)

    with {:ok, %RequestPlan.Input{model: model} = planning_input} <-
           resolve_input(model_spec, operation, input, opts, direct_model?),
         :ok <- maybe_validate_model(model, validate_model_op),
         {:ok, provider_module} <- Adapter.resolve(model, operation, dispatch_opts),
         {:ok, normalized_opts} <-
           Options.normalize_namespaced_provider_options(
             provider_module,
             operation,
             model,
             planning_input.options
           ) do
      {:ok, %{planning_input | options: normalized_opts}, provider_module}
    end
  end

  @spec prepare(atom(), term(), term(), keyword(), keyword()) ::
          {:ok, Request.t(), RequestPlan.Input.t()} | {:error, term()}
  def prepare(operation, model_spec, input, opts, config \\ []) do
    with {:ok, planning_input, provider_module} <-
           resolve(operation, model_spec, input, opts, config),
         {:ok, request} <- prepare_plan(planning_input, provider_module) do
      {:ok, request, planning_input}
    end
  end

  @spec prepare_plan(RequestPlan.Input.t(), module()) ::
          {:ok, Request.t()} | {:error, term()}
  def prepare_plan(%RequestPlan.Input{} = planning_input, provider_module) do
    case RequestPlan.from_input(planning_input, provider_module, :finch) do
      {:ok, plan} -> Runtime.prepare(plan, planning_input.input)
      {:error, _reason} = error -> error
    end
  end

  @spec execute_plan(
          RequestPlan.Input.t(),
          module(),
          TimeoutBudget.deadline(),
          Runtime.result_policy()
        ) :: {:ok, term()} | {:error, term()}
  def execute_plan(%RequestPlan.Input{} = planning_input, provider_module, deadline, policy) do
    case RequestPlan.from_input(planning_input, provider_module, :finch) do
      {:ok, plan} -> Runtime.execute(plan, planning_input.input, deadline, policy)
      {:error, _reason} = error -> error
    end
  end

  @spec run(atom(), term(), term(), keyword(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def run(operation, model_spec, input, opts, config \\ []) do
    tuple_operation = Keyword.get(config, :tuple_operation, operation)

    opts =
      if Keyword.get(config, :merge_tuple_defaults, true) do
        ModelInput.merge_tuple_defaults(model_spec, tuple_operation, opts)
      else
        opts
      end

    deadline = Keyword.get_lazy(config, :deadline, fn -> TimeoutBudget.deadline(opts) end)
    policy = Keyword.get_lazy(config, :result_policy, fn -> result_policy(config) end)

    case resolve(operation, model_spec, input, opts, config) do
      {:ok, planning_input, provider_module} ->
        execute_plan(planning_input, provider_module, deadline, policy)

      {:error, _reason} = error ->
        error
    end
  end

  @spec execute_timed(
          Request.t(),
          TimeoutBudget.deadline(),
          :result | :detailed,
          (HTTPResponse.t(), map() | nil -> {:ok, term()} | {:error, term()}),
          keyword()
        ) :: {:ok, term()} | {:error, term()}
  def execute_timed(request, deadline, return_mode, on_success, policy_opts \\ []) do
    started_at = if return_mode == :detailed, do: System.monotonic_time()

    policy =
      policy_opts
      |> Keyword.put(:on_success, fn response ->
        on_success.(response, request_timings(started_at))
      end)
      |> result_policy()

    Runtime.execute_prepared(request, deadline, policy)
  end

  @spec wrap_detailed(
          :result | :detailed,
          module(),
          term(),
          HTTPResponse.t(),
          LLMDB.Model.t(),
          keyword()
        ) :: {:ok, term()}
  def wrap_detailed(:result, _detailed_mod, result, _response, _model, _meta_opts) do
    {:ok, result}
  end

  def wrap_detailed(:detailed, detailed_mod, result, response, model, meta_opts) do
    call_metadata = CallMetadata.from_http_response(response, model, meta_opts)
    {:ok, struct!(detailed_mod, result: result, call_metadata: call_metadata)}
  end

  @spec result_policy(keyword()) :: Runtime.result_policy()
  def result_policy(opts \\ []) do
    failure = Keyword.get(opts, :failure, "Request failed")
    on_success = Keyword.get(opts, :on_success, fn %HTTPResponse{body: body} -> {:ok, body} end)
    error_body = Keyword.get(opts, :error_body)

    fn
      %HTTPResponse{status: status} = response when status in 200..299 ->
        on_success.(response)

      %HTTPResponse{status: status, body: body} ->
        mapped_body = if is_function(error_body, 1), do: error_body.(body), else: body
        http_error(status, mapped_body, failure)
    end
  end

  @spec http_error(HTTPResponse.t(), String.t()) :: {:error, Exception.t()}
  def http_error(%HTTPResponse{status: status, body: body}, failure \\ "Request failed") do
    http_error(status, body, failure)
  end

  @spec http_error(term(), term(), String.t()) :: {:error, Exception.t()}
  def http_error(status, body, failure) do
    {:error, HTTPErrorMapping.from_response(:operation, status, nil, body, failure: failure)}
  end

  defp resolve_input(%LLMDB.Model{} = model, operation, input, opts, true) do
    {:ok, %RequestPlan.Input{operation: operation, model: model, input: input, options: opts}}
  end

  defp resolve_input(model_spec, operation, input, opts, _direct?) do
    RequestPlan.Input.resolve(model_spec, operation, input, opts)
  end

  defp maybe_validate_model(_model, nil), do: :ok

  defp maybe_validate_model(model, operation) do
    case ModelOperation.validate_resolved_model(model, operation) do
      {:ok, _model} -> :ok
      {:error, _reason} = error -> error
    end
  end

  def invalid_options(other) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "opts: expected a keyword list, got: #{inspect(other)}"
     )}
  end

  defp request_timings(started_at) when is_integer(started_at) do
    duration = System.monotonic_time() - started_at
    microseconds = System.convert_time_unit(duration, :native, :microsecond)

    if microseconds > 0, do: %{request_ms: microseconds / 1_000}
  end

  defp request_timings(nil), do: nil
end

defmodule ReqLLM.RequestPlan.Input do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter

  @router_operations [:chat, :object]

  @enforce_keys [:operation, :model, :input, :options]
  defstruct @enforce_keys ++ [router: nil, resolved_provider_options: nil]

  @type t :: %__MODULE__{
          operation: atom(),
          model: LLMDB.Model.t(),
          input: term(),
          options: keyword(),
          resolved_provider_options: ReqLLM.Provider.Options.Namespace.resolution() | nil,
          router: ReqLLM.Router.t() | nil
        }

  @doc """
  Resolves the model for one execution operation before request planning.

  Chat and object operations accept a `ReqLLM.Router` value. The Router receives
  the normalized request built from `input` and `opts`; the planning input then
  holds the routed model, the Router's normalized context as its input, and the
  options without `:routing_context`. Every other value, and every other
  operation, resolves through `ReqLLM.model/1` and keeps `input` and `opts`
  unchanged. Errors from the Router request, the Router, and model resolution
  pass through unchanged.
  """
  @spec resolve(term(), atom(), term(), keyword()) :: {:ok, t()} | {:error, term()}
  def resolve(model_input, operation, input, opts) do
    with :ok <- validate_operation(operation) do
      if router_input?(model_input, operation) do
        resolve_router(model_input, operation, input, opts)
      else
        resolve_direct(model_input, operation, input, opts)
      end
    end
  end

  defp router_input?(model_input, operation) when operation in @router_operations,
    do: ReqLLM.Router.implementation?(model_input)

  defp router_input?(_model_input, _operation), do: false

  defp resolve_router(router, operation, input, opts) do
    with {:ok, request, request_opts} <- ReqLLM.Router.Request.build(input, opts),
         {:ok, model} <- ReqLLM.Router.resolve(router, request) do
      {:ok,
       %__MODULE__{
         operation: operation,
         model: model,
         input: request.context,
         options: request_opts,
         router: router
       }}
    end
  end

  defp resolve_direct(model_input, operation, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_input) do
      {:ok, %__MODULE__{operation: operation, model: model, input: input, options: opts}}
    end
  end

  @spec validate_operation(term()) :: :ok | {:error, Exception.t()}
  def validate_operation(operation) do
    case ReqLLM.Operation.Descriptor.fetch(operation) do
      {:ok, _descriptor} ->
        :ok

      :error ->
        {:error,
         Parameter.exception(
           parameter: "unsupported request-plan operation: #{inspect(operation)}"
         )}
    end
  end
end

defmodule ReqLLM.Provider.Adapter do
  @moduledoc false

  alias ReqLLM.Evaluation.Execution
  alias ReqLLM.Providers
  alias ReqLLM.Providers.CatalogGateway

  @doc """
  Selects the adapter for a resolved model. Registered providers have priority.
  Pass only dispatch options, such as `stream: true`, to the catalog gateway.
  Evaluation also requires a matching execution protocol.
  """
  @spec resolve(LLMDB.Model.t(), atom(), keyword()) :: {:ok, module()} | {:error, term()}
  def resolve(model, operation, dispatch_opts \\ [])

  def resolve(%LLMDB.Model{} = model, :evaluate, opts) do
    with {:ok, execution} <- Execution.contract(model) do
      case Providers.get(model.provider) do
        {:ok, provider} -> Execution.provider(model, execution, provider)
        {:error, _} -> from_catalog(model, :evaluate, opts)
      end
    end
  end

  def resolve(%LLMDB.Model{} = model, operation, opts) do
    case Providers.get(model.provider) do
      {:error, _} when operation in [:chat, :object, :rerank, :transcription] ->
        from_catalog(model, operation, opts)

      result ->
        result
    end
  end

  defp from_catalog(model, operation, opts) do
    with {:ok, _contract} <- CatalogGateway.contract(model, operation, opts) do
      {:ok, CatalogGateway}
    end
  end

  @spec executable?(LLMDB.Model.t(), atom()) :: boolean()
  def executable?(model, operation \\ :text)

  def executable?(%LLMDB.Model{} = model, operation) when operation in [:text, :all],
    do: match?({:ok, _}, resolve(model, :chat))

  def executable?(%LLMDB.Model{} = model, operation)
      when operation in [:transcription, :evaluate],
      do: match?({:ok, _}, resolve(model, operation))

  def executable?(%LLMDB.Model{} = model, _operation),
    do: match?({:ok, _}, Providers.get(model.provider))

  @doc "Pass a bound protocol to a first-party encoder. Other providers keep prepare_request/4."
  @spec prepare_request(ReqLLM.RequestPlan.t(), term()) ::
          {:ok, ReqLLM.HTTP.Request.t()} | {:error, term()}
  def prepare_request(%ReqLLM.RequestPlan{} = plan, input) do
    host = plan.provider_module

    if plan.operation in [:chat, :object] and plan.wire_protocol != :provider and
         ReqLLM.Provider.Declarations.first_party_module?(host, :prepare_planned_request, 2) do
      host.prepare_planned_request(plan, input)
    else
      prepare_request(host, plan.operation, plan.model, input, plan.options)
    end
  end

  @doc """
  Checks the provider request before it reaches HTTP dispatch.
  """
  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, ReqLLM.HTTP.Request.t()} | {:error, term()}
  def prepare_request(provider_module, operation, model, input, opts) do
    case provider_module.prepare_request(operation, model, input, opts) do
      {:ok, %ReqLLM.HTTP.Request{}} = result ->
        result

      {:error, _} = result ->
        result

      _ ->
        {:error,
         ReqLLM.Error.Invalid.Provider.exception(
           message:
             "#{inspect(provider_module)}.prepare_request/4 must return {:ok, %ReqLLM.HTTP.Request{}} or {:error, reason}"
         )}
    end
  end

  @doc """
  Returns the provider's stream transport or the existing HTTP fallback.
  Optional callback checks deliberately do not load the provider module.
  """
  @spec stream_transport(module(), LLMDB.Model.t(), keyword()) :: :http | :websocket | :in_process
  def stream_transport(provider_module, model, opts) do
    if function_exported?(provider_module, :stream_transport, 2) do
      provider_module.stream_transport(model, opts)
    else
      :http
    end
  end

  @doc """
  Returns the request-specific protocol parser or nil, leaving the fallback to
  the existing stream decoder. This does not load the provider module.
  """
  @spec stream_protocol_parser(module(), LLMDB.Model.t(), keyword()) :: function() | nil
  def stream_protocol_parser(provider_module, model, opts) do
    if function_exported?(provider_module, :stream_protocol_parser, 2) do
      provider_module.stream_protocol_parser(model, opts)
    end
  end

  @doc """
  Calls the in-process startup callback without enumerating or normalizing its
  result. Missing callbacks retain the client's existing missing_callback tuple.
  Detection does not load the provider module.
  """
  @spec attach_in_process_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
          {:ok, Enumerable.t() | ReqLLM.Provider.InProcessStream.t()} | {:error, term()}
  def attach_in_process_stream(provider_module, model, context, opts) do
    if function_exported?(provider_module, :attach_in_process_stream, 3) do
      provider_module.attach_in_process_stream(model, context, opts)
    else
      {:error, {:missing_callback, :attach_in_process_stream, 3}}
    end
  end

  @doc """
  Calls the existing WebSocket hook without changing its configuration. A missing
  hook returns false, matching the current client's callback guard; the client
  retains ownership of its model-specific error and transport error wrappers.
  Detection does not load the provider module.
  """
  @spec attach_websocket_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
          {:ok, map()} | {:error, term()} | false
  def attach_websocket_stream(provider_module, model, context, opts) do
    with true <- function_exported?(provider_module, :attach_websocket_stream, 3) do
      provider_module.attach_websocket_stream(model, context, opts)
    end
  end
end

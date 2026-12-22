defmodule ReqLLM.Provider.Adapter do
  @moduledoc false

  @planned_requests [
    {ReqLLM.Providers.OpenAI, :chat},
    {ReqLLM.Providers.Anthropic, :chat},
    {ReqLLM.Providers.Anthropic, :object},
    {ReqLLM.Providers.OpenAI, :object}
  ]

  @provider_dispatch_operations ReqLLM.OperationDefinition.provider_dispatch_operations()

  @doc """
  Selects the existing provider for an already resolved model. Chat, object,
  rerank, transcription, and evaluation requests can use the catalog gateway fallback;
  other operations retain the provider registry lookup. `dispatch_opts` are the existing dispatch options,
  currently `[]` for buffered requests or `[stream: true]` for streams, not the
  complete request options. Preserve each call site's dispatch options when
  migrating it; they reach ProviderDispatch unchanged.
  """
  @spec resolve(LLMDB.Model.t(), atom(), keyword()) :: {:ok, module()} | {:error, term()}
  def resolve(model, operation, dispatch_opts \\ [])

  def resolve(%LLMDB.Model{} = model, operation, dispatch_opts)
      when operation in @provider_dispatch_operations do
    ReqLLM.ProviderDispatch.get(model, operation, dispatch_opts)
  end

  def resolve(%LLMDB.Model{} = model, _operation, _dispatch_opts) do
    ReqLLM.provider(model.provider)
  end

  @doc """
  Calls the v1 preparation callback without resolving the model, processing
  options, or changing the provider's result. The provider still owns its Req
  pipeline, including attachment, encoding, decoding, and option translation.
  """
  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Req.Request.t()} | {:error, term()}
  def prepare_request(provider_module, operation, model, input, opts) do
    provider_module.prepare_request(operation, model, input, opts)
  end

  @doc """
  Prepares a request plan for a buffered call or stream setup. Only the exact provider module and operation
  pairs on the allowlist receive the plan itself, through their internal
  `prepare_planned_request/2`. Every other provider, including a replacement
  registered under a built-in provider ID or a module that defines a function of
  the same name, receives `prepare_request/4` with the plan's operation, model,
  input, and options unchanged.
  """
  @spec prepare_planned(ReqLLM.RequestPlan.t(), term()) ::
          {:ok, Req.Request.t()} | {:error, term()}
  def prepare_planned(plan, input) do
    if {plan.provider_module, plan.operation} in @planned_requests do
      plan.provider_module.prepare_planned_request(plan, input)
    else
      prepare_request(plan.provider_module, plan.operation, plan.model, input, plan.options)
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
  Calls the Finch startup callback directly, as the current Finch client does.
  A missing callback still raises UndefinedFunctionError. Provider defaults,
  including the legacy streaming_http/3 hook, remain provider-owned.
  """
  @spec attach_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), atom()) ::
          {:ok, Finch.Request.t()} | {:error, term()}
  def attach_stream(provider_module, model, context, opts, finch_name) do
    provider_module.attach_stream(model, context, opts, finch_name)
  end

  @doc """
  Builds the Finch request for a planned HTTP stream. Only the exact provider
  module and operation pairs on the allowlist receive the plan itself, through
  their internal `attach_planned_stream/4`. Every other provider, including a
  replacement registered under a built-in provider ID or a module that defines a
  function of the same name, receives `attach_stream/4` with the plan's model and
  the given context, options, and Finch name unchanged.
  """
  @spec attach_planned_stream(ReqLLM.RequestPlan.t(), ReqLLM.Context.t(), keyword(), atom()) ::
          {:ok, Finch.Request.t()} | {:error, term()}
  def attach_planned_stream(plan, context, opts, finch_name) do
    if {plan.provider_module, plan.operation} in @planned_requests do
      plan.provider_module.attach_planned_stream(plan, context, opts, finch_name)
    else
      attach_stream(plan.provider_module, plan.model, context, opts, finch_name)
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

  @doc false
  @spec attach_planned_websocket_stream(ReqLLM.RequestPlan.t(), ReqLLM.Context.t(), keyword()) ::
          {:ok, map()} | {:error, term()} | false
  def attach_planned_websocket_stream(plan, context, opts) do
    if plan.provider_module == ReqLLM.Providers.OpenAI and plan.operation in [:chat, :object] and
         function_exported?(plan.provider_module, :attach_websocket_stream, 3) do
      plan.provider_module.attach_planned_websocket_stream(plan, context, opts)
    else
      attach_websocket_stream(plan.provider_module, plan.model, context, opts)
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

defmodule ReqLLM.Provider.Adapter do
  @moduledoc false

  alias ReqLLM.Provider.Declarations
  alias ReqLLM.Provider.ResolvedExecution
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.RequestPlan

  @generation_operations [:chat, :object]

  @doc """
  Builds the plan-time execution record from values the plan already holds
  without calling provider routing or response-builder resolution.

  `wire_protocol` and `response_builder` remain nil until requested through
  `wire_protocol/1`, `response_builder/1`, or `resolve_execution/1`, avoiding
  unused per-request routing work.
  """
  @spec plan_execution(RequestPlan.t()) :: ResolvedExecution.t()
  def plan_execution(%RequestPlan{} = plan) do
    %ResolvedExecution{
      host: plan.model.provider,
      provider_module: plan.provider_module,
      api_module: plan.api_module,
      transport: plan.transport,
      result_policy: plan.result_policy
    }
  end

  @doc """
  Resolves the execution of a planned request from values the plan already
  holds. It calls no documented provider callback.

  `host` is the model's hosting provider and `provider_module` the module the
  operation boundary selected. `api_module` and `transport` are the plan's.
  `response_builder` is the module `ResponseBuilder.for_model/1` selects for a
  chat, object, or streamed request, and nil for other buffered operations.
  `result_policy` is the plan's.

  `wire_protocol` names the body format. The OpenAI and Anthropic request-plan
  surfaces state it first. Otherwise a first-party provider module states it
  through its internal `resolved_wire_protocol/3` declaration looked up via
  `ReqLLM.Provider.Declarations`, a pure function of the model, the operation,
  and the plan options. Custom modules, including custom modules registered
  under a first-party provider id, resolve to `:provider`.

  The plan options have not passed the provider's option validation yet, so a
  declaration that raises on them resolves to `:provider` and the provider
  reports the error as before.
  """
  @spec resolve_execution(RequestPlan.t()) :: ResolvedExecution.t()
  def resolve_execution(%RequestPlan{} = plan) do
    %ResolvedExecution{
      host: plan.model.provider,
      provider_module: plan.provider_module,
      wire_protocol: compute_wire_protocol(plan),
      api_module: plan.api_module,
      transport: plan.transport,
      response_builder: compute_response_builder(plan),
      result_policy: plan.result_policy
    }
  end

  @doc """
  Returns the wire protocol for a planned request, computing it lazily when the
  plan's execution record does not already hold one.
  """
  @spec wire_protocol(RequestPlan.t()) :: ResolvedExecution.wire_protocol()
  def wire_protocol(%RequestPlan{execution: %ResolvedExecution{wire_protocol: protocol}})
      when not is_nil(protocol),
      do: protocol

  def wire_protocol(%RequestPlan{} = plan), do: compute_wire_protocol(plan)

  @doc """
  Returns the response builder for a planned request, computing it lazily when
  the plan's execution record does not already hold one.
  """
  @spec response_builder(RequestPlan.t()) :: module() | nil
  def response_builder(%RequestPlan{execution: %ResolvedExecution{response_builder: builder}})
      when not is_nil(builder),
      do: builder

  def response_builder(%RequestPlan{} = plan), do: compute_response_builder(plan)

  @doc """
  Returns the provider module of a plan's resolved execution, or the plan's own
  provider module when the plan has no resolved execution.
  """
  @spec execution_provider_module(RequestPlan.t()) :: module()
  def execution_provider_module(%RequestPlan{
        execution: %ResolvedExecution{provider_module: provider_module}
      }),
      do: provider_module

  def execution_provider_module(%RequestPlan{provider_module: provider_module}),
    do: provider_module

  @doc """
  Returns the transport of a plan's resolved execution, or the plan's own
  transport when the plan has no resolved execution.
  """
  @spec execution_transport(RequestPlan.t()) :: RequestPlan.transport()
  def execution_transport(%RequestPlan{execution: %ResolvedExecution{transport: transport}}),
    do: transport

  def execution_transport(%RequestPlan{transport: transport}), do: transport

  defp compute_wire_protocol(%RequestPlan{surface: :openai_chat_completions}), do: :openai_chat
  defp compute_wire_protocol(%RequestPlan{surface: :openai_responses}), do: :openai_responses
  defp compute_wire_protocol(%RequestPlan{surface: :anthropic_messages}), do: :anthropic_messages

  defp compute_wire_protocol(%RequestPlan{provider_module: provider_module} = plan) do
    case Declarations.first_party(plan.model.provider, :resolved_wire_protocol, 3) do
      {:ok, ^provider_module} ->
        declared_wire_protocol(provider_module, plan)

      {:ok, _other_module} ->
        :provider

      :error ->
        if Declarations.first_party_module?(provider_module, :resolved_wire_protocol, 3) do
          declared_wire_protocol(provider_module, plan)
        else
          :provider
        end
    end
  end

  defp declared_wire_protocol(provider_module, %RequestPlan{} = plan) do
    provider_module.resolved_wire_protocol(plan.model, plan.operation, plan.options)
  rescue
    _error -> :provider
  end

  defp compute_response_builder(%RequestPlan{operation: operation, transport: :req})
       when operation not in @generation_operations,
       do: nil

  defp compute_response_builder(%RequestPlan{model: model}) do
    ResponseBuilder.for_model(model)
  rescue
    _error -> nil
  end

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
      when operation in [:chat, :object, :rerank, :transcription, :evaluate] do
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

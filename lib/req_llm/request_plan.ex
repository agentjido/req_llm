defmodule ReqLLM.RequestPlan do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter

  @responses_inference "Inferred OpenAI Responses because model wire metadata is absent"
  @chat_inference "Defaulted to OpenAI Chat Completions because model wire metadata is absent"

  @enforce_keys [
    :model,
    :operation,
    :provider,
    :surface,
    :transport,
    :options,
    :provider_module,
    :api_module
  ]
  defstruct @enforce_keys ++ [warnings: []]

  @type operation :: atom()

  @operations ReqLLM.OperationDefinition.operations()

  @type surface ::
          :provider
          | :openai_responses
          | :openai_chat_completions
          | :anthropic_messages
  @type transport :: :req | :finch | :websocket | :in_process

  @type t :: %__MODULE__{
          model: LLMDB.Model.t(),
          operation: operation(),
          provider: atom(),
          surface: surface(),
          transport: transport(),
          options: keyword(),
          provider_module: module(),
          api_module: module(),
          warnings: [binary()]
        }

  @doc """
  Resolves a static model and selects its provider once. The operation keeps
  both values through capability checks and request construction. Reranking
  accepts caller-supplied model structs unchanged, including off-catalog routes.
  """
  @spec resolve(ReqLLM.model_input(), operation()) ::
          {:ok, LLMDB.Model.t(), module()} | {:error, term()}
  def resolve(model_input, operation) do
    with {:ok, model} <- operation_model(model_input, operation),
         {:ok, provider} <- ReqLLM.Provider.Adapter.resolve(model, operation) do
      {:ok, model, provider}
    end
  end

  defp operation_model(%LLMDB.Model{} = model, :rerank), do: {:ok, model}
  defp operation_model(input, _operation), do: ReqLLM.model(input)

  @doc """
  Builds a Req plan when the operation needs no changes between namespace
  normalization and preparation. Keep the caller's keyword order and warnings.
  """
  @spec buffered(LLMDB.Model.t(), operation(), module(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def buffered(model, operation, provider, opts) do
    with {:ok, normalized} <-
           ReqLLM.Provider.Options.normalize_namespaced_provider_options(
             provider,
             operation,
             model,
             opts
           ) do
      from_resolved(model, operation, provider, normalized, :req)
    end
  end

  @doc false
  @spec build(ReqLLM.model_input(), atom(), keyword()) :: {:ok, t()} | {:error, term()}
  def build(model_input, operation, opts \\ [])

  def build(_model_input, _operation, opts) when not is_list(opts) do
    invalid_parameter("options must be a keyword list, got: #{inspect(opts)}")
  end

  def build(model_input, operation, opts) do
    with :ok <- validate_options(opts),
         :ok <- validate_operation(operation),
         {merged_opts, warnings} <-
           ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(model_input, operation, opts),
         {:ok, model} <- ReqLLM.ModelResolution.resolve_for_plan(model_input) do
      build_plan(model, operation, merged_opts, warnings, nil)
    end
  end

  @doc """
  Confirms an execution plan inside a first-party provider callback.

  Reuse the provider's resolved model and the route selected at the operation
  boundary. Confirm that the registry still names the same provider. A changed
  wire protocol or model ID requires a fresh surface decision. Recheck the
  provider's prepared options for errors, warnings and legacy transport metadata.
  Keep the original execution options in their original order.
  """
  @spec build_resolved(t(), LLMDB.Model.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def build_resolved(%__MODULE__{} = plan, %LLMDB.Model{} = model, opts) when is_list(opts) do
    with :ok <- validate_options(opts),
         :ok <- validate_operation(plan.operation) do
      build_plan(model, plan.operation, opts, [], plan)
    end
  end

  @doc false
  @spec confirm_stream(t() | nil, LLMDB.Model.t(), atom(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def confirm_stream(%__MODULE__{operation: operation} = plan, model, operation, opts) do
    with {:ok, resolved} <- ReqLLM.model(model) do
      build_resolved(plan, resolved, Keyword.put(opts, :stream, true))
    end
  end

  def confirm_stream(_plan, model, operation, opts) do
    build(model, operation, Keyword.put(opts, :stream, true))
  end

  defp build_plan(model, operation, opts, input_warnings, plan) do
    with :ok <- validate_execution(model, operation),
         {:ok, provider_module} <- ReqLLM.provider(model.provider),
         {:ok, normalized_opts, namespace_warnings} <-
           ReqLLM.Provider.Options.Precedence.resolve(
             provider_module,
             operation,
             model,
             opts
           ),
         {:ok, surface, api_module, surface_warnings} <-
           confirmed_surface(plan, model, provider_module),
         {:ok, transport, transport_warnings} <-
           resolve_transport(surface, normalized_opts) do
      options = if plan, do: plan.options, else: canonicalize(normalized_opts)
      warnings = input_warnings ++ namespace_warnings ++ surface_warnings ++ transport_warnings
      new(model, operation, provider_module, options, transport, {surface, api_module, warnings})
    end
  end

  defp confirmed_surface(
         %__MODULE__{provider_module: provider, warnings: warnings, surface: surface} = plan,
         model,
         provider
       )
       when surface != :provider and warnings in [[], [@responses_inference], [@chat_inference]] do
    if route_identity(plan.model) == route_identity(model) do
      {:ok, surface, plan.api_module, warnings}
    else
      resolve_surface(model, provider)
    end
  end

  defp confirmed_surface(_plan, model, provider), do: resolve_surface(model, provider)

  defp route_identity(model),
    do: {model.provider, model.provider_model_id || model.id, wire_protocol(model)}

  @doc """
  Describes an operation after its boundary has resolved the model, selected the
  provider module, and merged its options.

  This constructor does not resolve or enrich the model, look up a provider,
  process options, or call transport callbacks. The caller supplies the selected
  transport using plan values: `:req` for buffered requests, `:finch` for HTTP
  streams, `:websocket`, or `:in_process`. Options retain their order and values.

  OpenAI and Anthropic chat/object operations retain their existing surface
  resolution and WebSocket restrictions. Other routes use `:provider` with the
  selected provider module as `api_module`; their current callbacks still own
  endpoint and payload selection.
  Single and batch embeddings share `:embedding`. Video submission, polling,
  upload and retrieval use their existing distinct provider operation atoms.

  This is a description, not a capability check or an execution entry point.
  `build/3` remains the compatibility boundary for existing chat/object callers
  and the public diagnostic.
  """
  @spec from_resolved(LLMDB.Model.t(), operation(), module(), keyword(), transport()) ::
          {:ok, t()} | {:error, term()}
  def from_resolved(%LLMDB.Model{} = model, operation, provider_module, opts, transport) do
    with :ok <- validate_options(opts),
         :ok <- validate_resolved_operation(operation),
         :ok <- validate_resolved_transport(transport),
         {:ok, surface, api_module, warnings} <-
           resolve_operation_surface(model, operation, provider_module),
         :ok <- validate_resolved_surface_transport(surface, transport) do
      new(model, operation, provider_module, opts, transport, {surface, api_module, warnings})
    end
  end

  @doc false
  @spec from_stream(LLMDB.Model.t(), operation(), module(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def from_stream(%LLMDB.Model{} = model, operation, provider_module, opts) do
    with {:ok, transport} <-
           normalize_stream_transport(
             ReqLLM.Provider.Adapter.stream_transport(provider_module, model, opts)
           ) do
      from_resolved_stream(model, operation, provider_module, opts, transport)
    end
  end

  @doc false
  @spec from_resolved_stream(LLMDB.Model.t(), operation(), module(), keyword(), transport()) ::
          {:ok, t()} | {:error, term()}
  def from_resolved_stream(%LLMDB.Model{} = model, operation, provider_module, opts, transport) do
    with :ok <- validate_options(opts),
         :ok <- validate_resolved_transport(transport) do
      route = stream_surface(model, operation, provider_module)
      new(model, operation, provider_module, opts, transport, route)
    end
  end

  defp new(model, operation, provider_module, opts, transport, {surface, api_module, warnings}) do
    {:ok,
     %__MODULE__{
       model: model,
       operation: operation,
       provider: model.provider,
       surface: surface,
       transport: transport,
       options: opts,
       provider_module: provider_module,
       api_module: api_module,
       warnings: warnings
     }}
  end

  @doc false
  @spec metadata(t()) :: map()
  def metadata(%__MODULE__{} = plan) do
    Map.take(plan, [
      :operation,
      :provider,
      :surface,
      :transport,
      :provider_module,
      :api_module,
      :warnings
    ])
  end

  @doc false
  @spec openai_surface(LLMDB.Model.t()) ::
          {:ok, :openai_responses | :openai_chat_completions, module(), [binary()]}
          | {:error, term()}
  def openai_surface(%LLMDB.Model{provider: :openai} = model) do
    resolve_openai_surface(model)
  end

  def openai_surface(%LLMDB.Model{provider: provider}) do
    invalid_parameter("OpenAI surface resolution does not support provider #{inspect(provider)}")
  end

  defp validate_resolved_operation(operation) when operation in @operations, do: :ok

  defp validate_resolved_operation(operation),
    do: invalid_parameter("unsupported request-plan operation: #{inspect(operation)}")

  defp validate_resolved_transport(transport)
       when transport in [:req, :finch, :websocket, :in_process],
       do: :ok

  defp validate_resolved_transport(transport),
    do: invalid_parameter("unsupported request-plan transport: #{inspect(transport)}")

  defp normalize_stream_transport(:http), do: {:ok, :finch}
  defp normalize_stream_transport(:websocket), do: {:ok, :websocket}
  defp normalize_stream_transport(:in_process), do: {:ok, :in_process}

  defp validate_resolved_surface_transport(:provider, _transport), do: :ok

  defp validate_resolved_surface_transport(surface, transport),
    do: validate_transport_surface(surface, true, transport)

  defp resolve_operation_surface(model, operation, provider_module)
       when operation in [:chat, :object] and
              provider_module in [ReqLLM.Providers.OpenAI, ReqLLM.Providers.Anthropic] do
    resolve_surface(model, provider_module)
  end

  defp resolve_operation_surface(_model, _operation, provider_module),
    do: {:ok, :provider, provider_module, []}

  defp stream_surface(model, operation, provider_module) do
    case resolve_operation_surface(model, operation, provider_module) do
      {:ok, surface, api_module, warnings} -> {surface, api_module, warnings}
      {:error, _reason} -> {:provider, provider_module, []}
    end
  end

  defp validate_options(opts) do
    if Keyword.keyword?(opts) do
      :ok
    else
      invalid_parameter("options must be a keyword list, got: #{inspect(opts)}")
    end
  end

  defp validate_operation(operation) when operation in [:chat, :object], do: :ok

  defp validate_operation(operation) do
    invalid_parameter(
      "request planning supports only :chat and :object operations, got: #{inspect(operation)}"
    )
  end

  defp validate_execution(%LLMDB.Model{catalog_only: true}, _operation) do
    invalid_parameter("the model is catalog-only")
  end

  defp validate_execution(%LLMDB.Model{execution: %{text: %{supported: false}}}, :chat) do
    invalid_parameter("the model does not support :chat")
  end

  defp validate_execution(%LLMDB.Model{execution: %{object: %{supported: false}}}, :object) do
    invalid_parameter("the model does not support :object")
  end

  defp validate_execution(_model, _operation), do: :ok

  defp resolve_surface(%LLMDB.Model{provider: :openai} = model, provider_module) do
    if provider_module == ReqLLM.Providers.OpenAI do
      openai_surface(model)
    else
      invalid_parameter(
        "provider :openai resolves to unsupported request-plan module #{inspect(provider_module)}"
      )
    end
  end

  defp resolve_surface(%LLMDB.Model{provider: :anthropic} = model, provider_module) do
    if provider_module == ReqLLM.Providers.Anthropic do
      case wire_protocol(model) do
        nil ->
          {:ok, :anthropic_messages, ReqLLM.Providers.Anthropic, []}

        "anthropic_messages" ->
          {:ok, :anthropic_messages, ReqLLM.Providers.Anthropic, []}

        protocol ->
          invalid_surface(model, protocol)
      end
    else
      invalid_parameter(
        "provider :anthropic resolves to unsupported request-plan module #{inspect(provider_module)}"
      )
    end
  end

  defp resolve_surface(%LLMDB.Model{provider: provider}, _provider_module) do
    invalid_parameter(
      "request planning does not define an execution surface for provider #{inspect(provider)}"
    )
  end

  defp resolve_openai_surface(model) do
    case wire_protocol(model) do
      "openai_responses" ->
        {:ok, :openai_responses, ReqLLM.Providers.OpenAI.ResponsesAPI, []}

      "openai_chat" ->
        {:ok, :openai_chat_completions, ReqLLM.Providers.OpenAI.ChatAPI, []}

      nil ->
        infer_openai_surface(model)

      protocol ->
        invalid_surface(model, protocol)
    end
  end

  defp infer_openai_surface(model) do
    model_id = model.provider_model_id || model.id

    if ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(model_id) do
      {:ok, :openai_responses, ReqLLM.Providers.OpenAI.ResponsesAPI, [@responses_inference]}
    else
      {:ok, :openai_chat_completions, ReqLLM.Providers.OpenAI.ChatAPI, [@chat_inference]}
    end
  end

  defp invalid_surface(model, protocol) do
    invalid_parameter(
      "wire protocol #{inspect(protocol)} is invalid for provider #{inspect(model.provider)}"
    )
  end

  defp resolve_transport(surface, opts) do
    with {:ok, stream?} <- stream?(opts),
         {:ok, requested, explicit?} <- requested_stream_transport(opts),
         :ok <- validate_transport_surface(surface, stream?, requested) do
      transport = selected_transport(stream?, requested)
      warnings = transport_warnings(stream?, explicit?)
      {:ok, transport, warnings}
    end
  end

  defp stream?(opts) do
    case Keyword.get(opts, :stream, false) do
      value when is_boolean(value) -> {:ok, value}
      value -> invalid_parameter(":stream must be a boolean, got: #{inspect(value)}")
    end
  end

  defp requested_stream_transport(opts) do
    with :ok <- validate_internal_stream_transport(opts) do
      case provider_option(opts, :openai_stream_transport, :none) do
        :none -> {:ok, :http, false}
        value when value in [:sse, "sse"] -> {:ok, :http, true}
        value when value in [:websocket, "websocket"] -> {:ok, :websocket, true}
        value -> invalid_parameter("unsupported OpenAI stream transport: #{inspect(value)}")
      end
    end
  end

  defp validate_internal_stream_transport(opts) do
    case Keyword.fetch(opts, :stream_transport) do
      :error ->
        :ok

      {:ok, value} when value in [:http, :websocket] ->
        :ok

      {:ok, value} ->
        invalid_parameter("unsupported internal stream transport: #{inspect(value)}")
    end
  end

  defp provider_option(opts, key, default) do
    case Keyword.get(opts, :provider_options, []) do
      provider_opts when is_list(provider_opts) -> Keyword.get(provider_opts, key, default)
      provider_opts when is_map(provider_opts) -> Map.get(provider_opts, key, default)
      _provider_opts -> default
    end
  end

  defp validate_transport_surface(:openai_responses, true, :websocket), do: :ok

  defp validate_transport_surface(surface, true, :websocket) do
    invalid_parameter("WebSocket transport is not supported by #{surface_name(surface)}")
  end

  defp validate_transport_surface(_surface, _stream?, _transport), do: :ok

  defp selected_transport(false, _requested), do: :req
  defp selected_transport(true, :http), do: :finch
  defp selected_transport(true, :websocket), do: :websocket

  defp transport_warnings(false, true),
    do: ["Ignored streaming transport selection for a non-streaming request plan"]

  defp transport_warnings(_stream?, _explicit?), do: []

  defp surface_name(:openai_chat_completions), do: "OpenAI Chat Completions"
  defp surface_name(:anthropic_messages), do: "Anthropic Messages"

  defp canonicalize(value) when is_list(value) do
    if Keyword.keyword?(value) do
      value
      |> Enum.map(fn {key, item} -> {key, canonicalize(item)} end)
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    else
      Enum.map(value, &canonicalize/1)
    end
  end

  defp canonicalize(%_{} = struct), do: struct

  defp canonicalize(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {key, canonicalize(item)} end)
  end

  defp canonicalize(value), do: value

  defp wire_protocol(%LLMDB.Model{extra: extra}) when is_map(extra) do
    wire = Map.get(extra, :wire) || Map.get(extra, "wire")

    case wire do
      wire when is_map(wire) -> Map.get(wire, :protocol) || Map.get(wire, "protocol")
      _wire -> nil
    end
  end

  defp wire_protocol(%LLMDB.Model{}), do: nil

  defp invalid_parameter(message) do
    {:error, Parameter.exception(parameter: message)}
  end
end

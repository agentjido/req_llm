defmodule ReqLLM.RequestPlan do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Provider.Declarations
  alias ReqLLM.RequestPlan.Input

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
  defstruct @enforce_keys ++
              [warnings: [], router: nil, result_policy: nil, runtime_actions: [], execution: nil]

  @type operation :: atom()
  @type result_policy :: {module(), atom()}

  @operations ReqLLM.ModelOperation.execution_operations()

  @type surface ::
          :provider
          | :openai_responses
          | :openai_chat_completions
          | :anthropic_messages
  @type transport :: :finch | :websocket | :in_process

  @type t :: %__MODULE__{
          model: LLMDB.Model.t(),
          operation: operation(),
          provider: atom(),
          surface: surface(),
          transport: transport(),
          options: keyword(),
          provider_module: module(),
          api_module: module(),
          warnings: [binary()],
          router: ReqLLM.Router.t() | nil,
          result_policy: result_policy() | nil,
          runtime_actions: [ReqLLM.ModelOperation.runtime_action()],
          execution: ReqLLM.Provider.ResolvedExecution.t() | nil
        }

  @doc """
  Plans one execution operation from a resolved planning input.

  `ReqLLM.RequestPlan.Input.resolve/4` produces the input for a direct model or a
  Router. The operation boundary selects the provider module and finishes its
  own option and input processing before it calls this constructor, so the
  input's options are the provider-facing options.

  `:finch` plans a buffered or streaming HTTP request, `:stream` selects the
  provider's stream transport, `:declared` normalizes options and resolves a
  provider's declared chat/object surface and transport, and an explicit stream
  transport plans that transport directly. The plan records the Router, the
  operation's runtime actions, and its result policy from `ReqLLM.ModelOperation`:
  the buffered policy when `stream: false` and the stream policy for streams.
  An operation without a stream policy cannot plan a stream.

  Every constructor populates `execution` at plan time via
  `ReqLLM.Provider.Adapter.plan_execution/1`, carrying `host`,
  `provider_module`, `api_module`, `transport`, and `result_policy`.

  Declared-surface callers plan through this constructor with named options:

    * `:surface` - a `{surface, api_module, warnings}` value the caller already
      resolved from the provider's declared request surface. The plan uses it
      for every transport instead of resolving the operation surface, so a
      missing or invalid declaration is the caller's error, not a fallback to
      `:provider`.
    * `:operation_policy` - `false` leaves the result policy nil and the
      runtime actions empty. The default is `true` (and `false` for `:declared`).
    * `:input_warnings` - warnings gathered before `from_input/4` (such as
      tuple-model default warnings) to prepend in deterministic order.
  """
  @spec from_input(Input.t(), module(), transport() | :stream | :declared, keyword()) ::
          {:ok, t()} | {:error, term()}
  def from_input(input, provider_module, transport, plan_opts \\ [])

  def from_input(%Input{operation: operation} = input, provider_module, :declared, plan_opts) do
    with :ok <- validate_options(input.options),
         :ok <- validate_operation(operation),
         {:ok, namespaced_opts, namespace_warnings} <-
           ReqLLM.Provider.Options.Namespace.normalize(
             provider_module,
             operation,
             input.model,
             input.options
           ),
         {:ok, flat_opts} <-
           ReqLLM.Provider.Options.normalize_flat_provider_options(
             provider_module,
             namespaced_opts
           ),
         normalized_opts <- normalize_options(flat_opts),
         {:ok, surface, api_module, surface_warnings} <-
           resolve_surface(input.model, provider_module),
         {:ok, transport, stream?, transport_warnings} <-
           resolve_transport(surface, normalized_opts),
         {:ok, plan} <-
           from_input(
             %{input | options: canonicalize(normalized_opts)},
             provider_module,
             transport,
             surface: {surface, api_module, surface_warnings},
             stream?: stream?,
             operation_policy: Keyword.get(plan_opts, :operation_policy, false)
           ) do
      input_warnings = Keyword.get(plan_opts, :input_warnings, [])

      {:ok,
       %{
         plan
         | warnings: input_warnings ++ namespace_warnings ++ plan.warnings ++ transport_warnings
       }}
    end
  end

  def from_input(%Input{operation: operation} = input, provider_module, transport, plan_opts) do
    stream? = Keyword.get(plan_opts, :stream?, stream_requested?(input.options, transport))

    with :ok <- validate_resolved_operation(operation),
         {:ok, plan} <-
           plan_input(
             input,
             provider_module,
             transport,
             Keyword.get(plan_opts, :surface),
             stream?
           ),
         {:ok, plan} <-
           put_operation_policy(
             %{plan | router: input.router},
             Keyword.get(plan_opts, :operation_policy, true),
             stream?
           ) do
      {:ok, put_execution(plan)}
    end
  end

  defp put_operation_policy(plan, false, _stream?), do: {:ok, plan}

  defp put_operation_policy(%__MODULE__{operation: operation} = plan, true, stream?) do
    case operation_result_policy(operation, plan.transport, stream?) do
      {:ok, result_policy} ->
        {:ok,
         %{
           plan
           | result_policy: result_policy,
             runtime_actions: ReqLLM.ModelOperation.runtime_actions(operation)
         }}

      {:error, _reason} = error ->
        error
    end
  end

  defp put_execution(%__MODULE__{} = plan) do
    %{plan | execution: Adapter.plan_execution(plan)}
  end

  @doc """
  Plans a stream started by a low-level stream entry point from a resolved
  planning input.

  The caller chooses the operation atom. An operation with a stream result
  policy plans as `from_input/3`. Any other atom, including one without an
  execution descriptor, keeps the existing stream constructor behavior: the
  plan has no Router, result policy, or runtime actions.
  """
  @spec from_stream_input(Input.t(), module(), transport() | :stream) ::
          {:ok, t()} | {:error, term()}
  def from_stream_input(%Input{operation: operation} = input, provider_module, transport)
      when transport != :declared do
    if stream_operation?(operation) do
      from_input(input, provider_module, transport, stream?: true)
    else
      case plan_input(input, provider_module, transport, nil, true) do
        {:ok, plan} -> {:ok, put_execution(plan)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp from_resolved(%LLMDB.Model{} = model, operation, provider_module, opts) do
    with :ok <- validate_options(opts),
         {:ok, surface, api_module, warnings} <-
           resolve_operation_surface(model, operation, provider_module) do
      {:ok,
       %__MODULE__{
         model: model,
         operation: operation,
         provider: model.provider,
         surface: surface,
         transport: :finch,
         options: opts,
         provider_module: provider_module,
         api_module: api_module,
         warnings: warnings
       }}
    end
  end

  defp from_stream(%LLMDB.Model{} = model, operation, provider_module, opts) do
    with {:ok, transport} <-
           normalize_stream_transport(Adapter.stream_transport(provider_module, model, opts)) do
      from_resolved_stream(model, operation, provider_module, opts, transport)
    end
  end

  defp from_resolved_stream(%LLMDB.Model{} = model, operation, provider_module, opts, transport) do
    with :ok <- validate_options(opts),
         :ok <- validate_resolved_transport(transport) do
      {surface, api_module, warnings} =
        stream_surface(model, operation, provider_module)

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
  end

  @doc false
  @spec openai_surface(LLMDB.Model.t()) ::
          {:ok, :openai_responses | :openai_chat_completions, module(), [binary()]}
          | {:error, term()}
  def openai_surface(%LLMDB.Model{provider: provider} = model) do
    case Declarations.first_party(provider, :resolved_openai_surface?, 0) do
      {:ok, provider_module} ->
        declared_surface(model, provider_module)

      :error ->
        invalid_parameter(
          "OpenAI surface resolution does not support provider #{inspect(provider)}"
        )
    end
  end

  defp plan_input(input, provider_module, transport, nil, stream?),
    do: plan_input(input, provider_module, transport, stream?)

  defp plan_input(input, provider_module, transport, {surface, api_module, warnings}, _stream?) do
    with :ok <- validate_options(input.options),
         :ok <- validate_resolved_transport(transport) do
      {:ok,
       %__MODULE__{
         model: input.model,
         operation: input.operation,
         provider: input.model.provider,
         surface: surface,
         transport: transport,
         options: input.options,
         provider_module: provider_module,
         api_module: api_module,
         warnings: warnings
       }}
    end
  end

  defp plan_input(input, provider_module, :stream, _stream?),
    do: from_stream(input.model, input.operation, provider_module, input.options)

  defp plan_input(input, provider_module, :finch, false),
    do: from_resolved(input.model, input.operation, provider_module, input.options)

  defp plan_input(input, provider_module, transport, _stream?),
    do:
      from_resolved_stream(
        input.model,
        input.operation,
        provider_module,
        input.options,
        transport
      )

  defp stream_requested?(_opts, transport) when transport in [:stream, :websocket, :in_process],
    do: true

  defp stream_requested?(opts, _transport) when is_list(opts) do
    if Keyword.keyword?(opts), do: Keyword.get(opts, :stream, false) == true, else: false
  end

  defp stream_requested?(_opts, _transport), do: false

  defp stream_operation?(operation) do
    case ReqLLM.ModelOperation.descriptor(operation) do
      {:ok, %{stream_result_policy: policy}} -> not is_nil(policy)
      :error -> false
    end
  end

  defp operation_result_policy(operation, :finch, false),
    do: {:ok, ReqLLM.ModelOperation.result_policy(operation)}

  defp operation_result_policy(operation, _transport, _stream?) do
    case ReqLLM.ModelOperation.stream_result_policy(operation) do
      nil -> invalid_parameter("request-plan operation #{inspect(operation)} cannot stream")
      result_policy -> {:ok, result_policy}
    end
  end

  defp validate_resolved_operation(operation) when operation in @operations, do: :ok

  defp validate_resolved_operation(operation),
    do: invalid_parameter("unsupported request-plan operation: #{inspect(operation)}")

  defp validate_resolved_transport(transport)
       when transport in [:finch, :websocket, :in_process],
       do: :ok

  defp validate_resolved_transport(transport),
    do: invalid_parameter("unsupported request-plan transport: #{inspect(transport)}")

  defp normalize_stream_transport(:http), do: {:ok, :finch}
  defp normalize_stream_transport(:websocket), do: {:ok, :websocket}
  defp normalize_stream_transport(:in_process), do: {:ok, :in_process}

  defp resolve_operation_surface(model, operation, provider_module)
       when operation in [:chat, :object] do
    if Declarations.first_party_module?(provider_module, :resolved_request_surface, 2) do
      resolve_surface(model, provider_module)
    else
      {:ok, :provider, provider_module, []}
    end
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
    cond do
      not Keyword.keyword?(opts) ->
        invalid_parameter("options must be a keyword list, got: #{inspect(opts)}")

      Keyword.has_key?(opts, :req_http_options) ->
        invalid_parameter(
          ":req_http_options was removed in ReqLLM 2.0; pass :http_options instead"
        )

      true ->
        :ok
    end
  end

  defp validate_operation(operation) when operation in [:chat, :object], do: :ok

  defp validate_operation(operation) do
    invalid_parameter(
      "request planning supports only :chat and :object operations, got: #{inspect(operation)}"
    )
  end

  defp resolve_surface(%LLMDB.Model{provider: provider} = model, provider_module) do
    case Declarations.first_party(provider, :resolved_request_surface, 2) do
      {:ok, ^provider_module} ->
        declared_surface(model, provider_module)

      {:ok, _declaring_module} ->
        invalid_parameter(
          "provider #{inspect(provider)} resolves to unsupported request-plan module #{inspect(provider_module)}"
        )

      :error ->
        invalid_parameter(
          "request planning does not define an execution surface for provider #{inspect(provider)}"
        )
    end
  end

  @doc false
  @spec declared_fast_plan(LLMDB.Model.t(), atom(), module(), term(), keyword()) ::
          {:ok, t() | map()} | {:error, term()}
  def declared_fast_plan(%LLMDB.Model{} = model, operation, provider_module, context, opts) do
    if operation in [:chat, :object] and Keyword.keyword?(opts) and
         not needs_declared_transport_plan?(opts) do
      with {:ok, surface, api_module, warnings} <- declared_surface(model, provider_module) do
        {:ok,
         %{
           operation: operation,
           provider: model.provider,
           surface: surface,
           transport: :finch,
           provider_module: provider_module,
           api_module: api_module,
           warnings: warnings
         }}
      end
    else
      input = %Input{operation: operation, model: model, input: context, options: opts}
      from_input(input, provider_module, :declared, operation_policy: false)
    end
  end

  defp needs_declared_transport_plan?(opts) do
    Keyword.has_key?(opts, :stream?) or
      Keyword.has_key?(opts, :stream_transport) or
      not is_boolean(Keyword.get(opts, :stream, false)) or
      has_stream_transport_option?(Keyword.get(opts, :provider_options))
  end

  defp has_stream_transport_option?(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      Keyword.has_key?(opts, :openai_stream_transport) or
        Enum.any?(opts, fn {_k, v} -> has_stream_transport_option?(v) end)
    else
      false
    end
  end

  defp has_stream_transport_option?(opts) when is_map(opts) do
    Map.has_key?(opts, :openai_stream_transport) or
      Map.has_key?(opts, "openai_stream_transport") or
      Enum.any?(opts, fn {_k, v} -> has_stream_transport_option?(v) end)
  end

  defp has_stream_transport_option?(_other), do: false

  defp declared_surface(model, provider_module) do
    protocol = wire_protocol(model)

    case provider_module.resolved_request_surface(protocol, model) do
      {:ok, _surface, _api_module, _warnings} = surface -> surface
      :error -> invalid_surface(model, protocol)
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
      {:ok, transport, stream?, warnings}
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

  defp selected_transport(false, _requested), do: :finch
  defp selected_transport(true, :http), do: :finch
  defp selected_transport(true, :websocket), do: :websocket

  defp transport_warnings(false, true),
    do: ["Ignored streaming transport selection for a non-streaming request plan"]

  defp transport_warnings(_stream?, _explicit?), do: []

  defp surface_name(:openai_chat_completions), do: "OpenAI Chat Completions"
  defp surface_name(:anthropic_messages), do: "Anthropic Messages"

  defp normalize_options(opts) do
    case Keyword.pop(opts, :stream?) do
      {nil, rest} -> rest
      {value, rest} -> Keyword.put(rest, :stream, value)
    end
  end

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

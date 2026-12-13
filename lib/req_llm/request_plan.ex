defmodule ReqLLM.RequestPlan do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.ModelOperation
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Provider.Declarations
  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.ResponseBuilder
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
              [
                validated_http_options: :error,
                resolved_provider_options: nil,
                warnings: [],
                router: nil,
                mode: :buffered,
                wire_protocol: :provider,
                stream_decoder: nil,
                response_builder: nil,
                protocol_parser: nil,
                provider_route: nil
              ]

  @type operation :: atom()
  @operations ModelOperation.execution_operations()

  @typedoc """
  The body format a request uses, independent of the host that serves it.

    * `:openai_chat` - OpenAI Chat Completions (`messages`, `/chat/completions`).
    * `:openai_responses` - OpenAI Responses (`input`, `/responses`).
    * `:anthropic_messages` - Anthropic Messages (`messages`, `max_tokens`, content blocks).
    * `:google_gemini` - Google Gemini `generateContent` (`contents`, `generationConfig`).
    * `:google_interactions` - Google Interactions API (`/interactions`).
    * `:bedrock_converse` - Amazon Bedrock Converse (`/converse`, `/converse-stream`).
    * `:bedrock_meta_llama` - Amazon Bedrock InvokeModel Meta Llama prompt body (`prompt`, `max_gen_len`).
    * `:cohere_rerank` - Cohere rerank (`query`, `documents`, `top_n`).
    * `:provider` - Not classified; the provider module selects the format privately.
  """
  @type wire_protocol ::
          :openai_chat
          | :openai_responses
          | :anthropic_messages
          | :google_gemini
          | :google_interactions
          | :bedrock_converse
          | :bedrock_meta_llama
          | :cohere_rerank
          | :provider

  @wire_protocols [
    :openai_chat,
    :openai_responses,
    :anthropic_messages,
    :google_gemini,
    :google_interactions,
    :bedrock_converse,
    :bedrock_meta_llama,
    :cohere_rerank,
    :provider
  ]

  @doc false
  @spec wire_protocols() :: [wire_protocol()]
  def wire_protocols, do: @wire_protocols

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
          resolved_provider_options: Options.Namespace.resolution() | nil,
          validated_http_options: {:ok, term()} | :error,
          provider_module: module(),
          api_module: module(),
          warnings: [binary()],
          router: ReqLLM.Router.t() | nil,
          mode: :buffered | :stream,
          wire_protocol: wire_protocol(),
          stream_decoder: module() | nil,
          protocol_parser: function() | nil,
          provider_route: term(),
          response_builder: module() | nil
        }

  @doc """
  Select the host, transport and protocol for a resolved input.
  Declared plans also normalize public options and report transport warnings.
  """
  @spec from_input(Input.t(), module(), transport() | :stream | :declared, keyword()) ::
          {:ok, t()} | {:error, term()}
  def from_input(input, provider_module, transport, plan_opts \\ [])

  def from_input(%Input{operation: operation} = input, provider_module, :declared, plan_opts) do
    with {:ok, input} <- normalize_options(input),
         :ok <- validate_operation(operation),
         {:ok, flat_opts, namespace_warnings} <-
           Options.routing_options(provider_module, operation, input.model, input.options, input),
         opts = Options.normalize_stream_alias(flat_opts),
         {:ok, surface, api, warnings} <- resolve_surface(input.model, provider_module),
         {:ok, transport, stream?, transport_warnings} <- resolve_transport(surface, opts) do
      warnings =
        Keyword.get(plan_opts, :input_warnings, []) ++
          namespace_warnings ++ warnings ++ transport_warnings

      input =
        cond do
          !plan_opts[:preserve_options] ->
            %{input | options: canonicalize(opts)}

          operation == :object and input.options !== flat_opts ->
            input

          true ->
            Options.bind_input(input, provider_module, flat_opts, namespace_warnings)
        end

      build(input, provider_module, transport, stream?, surface, api, warnings)
    end
  end

  def from_input(%Input{} = input, provider_module, transport, plan_opts) do
    with :ok <- validate_resolved_operation(input.operation),
         {:ok, input} <- normalize_options(input) do
      stream? =
        transport in [:stream, :websocket, :in_process] or
          Keyword.get(plan_opts, :stream?, Keyword.get(input.options, :stream) == true)

      if stream? and not stream_operation?(input.operation) do
        invalid_parameter("request-plan operation #{inspect(input.operation)} cannot stream")
      else
        plan_input(input, provider_module, transport, stream?)
      end
    end
  end

  @doc "Low-level streams also accept provider-specific operation atoms."
  @spec from_stream_input(Input.t(), module(), transport() | :stream) ::
          {:ok, t()} | {:error, term()}
  def from_stream_input(%Input{} = input, provider_module, transport)
      when transport != :declared do
    with {:ok, input} <- normalize_options(input) do
      input = if stream_operation?(input.operation), do: input, else: %{input | router: nil}
      plan_input(input, provider_module, transport, true)
    end
  end

  defp stream_operation?(operation),
    do: match?({:ok, %{stream?: true}}, ModelOperation.descriptor(operation))

  defp plan_input(input, provider_module, :stream, true) do
    with {:ok, opts} <- stream_transport_options(input, provider_module) do
      select_transport(
        input,
        provider_module,
        Adapter.stream_transport(provider_module, input.model, opts)
      )
    end
  end

  defp plan_input(input, provider_module, transport, stream?) do
    with :ok <- validate_resolved_transport(transport) do
      case resolve_operation_surface(input.model, input.operation, provider_module) do
        {:ok, surface, api, warnings} ->
          build(input, provider_module, transport, stream?, surface, api, warnings)

        {:error, _} when stream? ->
          build(input, provider_module, transport, true, :provider, provider_module, [])

        {:error, _} = error ->
          error
      end
    end
  end

  defp stream_transport_options(input, provider_module) do
    if Declarations.first_party_module?(provider_module, :resolved_openai_surface?, 0) do
      with {:ok, opts, _warnings} <-
             Options.routing_options(
               provider_module,
               input.operation,
               input.model,
               input.options,
               input
             ) do
        {:ok, opts}
      end
    else
      {:ok, input.options}
    end
  end

  defp select_transport(input, provider_module, transport) do
    case transport do
      :http ->
        plan_input(input, provider_module, :finch, true)

      transport when transport in [:websocket, :in_process] ->
        plan_input(input, provider_module, transport, true)

      other ->
        invalid_parameter("unsupported request-plan transport: #{inspect(other)}")
    end
  end

  defp build(input, host, transport, stream?, surface, api, warnings) do
    route = protocol(input, host, surface, api, stream?)

    {:ok,
     %__MODULE__{
       model: input.model,
       provider: input.model.provider,
       operation: input.operation,
       options: input.options,
       resolved_provider_options: input.resolved_provider_options,
       validated_http_options: Keyword.fetch(input.options, :http_options),
       router: input.router,
       warnings: warnings,
       provider_module: host,
       api_module: api,
       surface: surface,
       transport: transport,
       mode: if(stream?, do: :stream, else: :buffered),
       wire_protocol: route.wire_protocol,
       stream_decoder: route.stream_decoder,
       provider_route: Map.get(route, :provider_route),
       protocol_parser: Map.get(route, :protocol_parser),
       response_builder: ResponseBuilder.for_protocol(input.model, route.wire_protocol)
     }}
  end

  defp protocol(_input, _host, :openai_chat_completions, api, _stream?),
    do: binding_for(:openai_chat, api)

  defp protocol(_input, _host, :openai_responses, api, _stream?),
    do: binding_for(:openai_responses, api)

  defp protocol(_input, _host, :anthropic_messages, api, _stream?),
    do: binding_for(:anthropic_messages, api)

  defp protocol(input, host, :provider, _api, stream?) do
    cond do
      Declarations.first_party_module?(host, :resolved_protocol, 4) ->
        opts = Keyword.put(input.options, :stream, stream?)
        host.resolved_protocol(input.model, input.operation, opts, input)

      Declarations.first_party_module?(host, :resolved_protocol, 3) ->
        opts = Keyword.put(input.options, :stream, stream?)
        host.resolved_protocol(input.model, input.operation, opts)

      Declarations.first_party_module?(host, :resolved_request_surface, 2) ->
        binding_for(:provider, host)

      Declarations.first_party_module?(host, :resolved_wire_protocol, 3) ->
        binding_for(
          host.resolved_wire_protocol(input.model, input.operation, input.options),
          host
        )

      true ->
        binding_for(:provider, host)
    end
  end

  defp binding_for(wire, decoder), do: %{wire_protocol: wire, stream_decoder: decoder}

  @doc "Keep credentials and request data out of the transport metadata."
  def metadata(plan),
    do:
      Map.take(plan, [
        :operation,
        :provider,
        :surface,
        :transport,
        :provider_module,
        :api_module,
        :warnings
      ])

  @doc false
  def declared(model, operation, provider, context, opts) do
    input = %Input{model: model, operation: operation, input: context, options: opts}

    from_input(input, provider, :declared, preserve_options: true)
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

  defp validate_resolved_operation(operation) when operation in @operations, do: :ok

  defp validate_resolved_operation(operation),
    do: invalid_parameter("unsupported request-plan operation: #{inspect(operation)}")

  defp validate_resolved_transport(transport)
       when transport in [:finch, :websocket, :in_process],
       do: :ok

  defp validate_resolved_transport(transport),
    do: invalid_parameter("unsupported request-plan transport: #{inspect(transport)}")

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

  defp normalize_options(%Input{options: opts} = input) do
    if Keyword.keyword?(opts) do
      with {:ok, normalized} <- Options.normalize_http_options(opts, :preserve) do
        {:ok, %{input | options: normalized}}
      end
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

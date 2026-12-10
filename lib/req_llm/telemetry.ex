defmodule ReqLLM.Telemetry do
  @moduledoc """
  Native `:telemetry` emitter for ReqLLM request and reasoning lifecycle.

  Every event for a logical request shares the same `request_id`, so request
  lifecycle, reasoning lifecycle, and token usage can be correlated without
  provider-specific parsing. The OpenTelemetry bridge (`ReqLLM.OpenTelemetry`)
  is built on top of these events — attach handlers here for billing, tenant
  attribution, or any integration that should not depend on an OpenTelemetry
  SDK.

  ## Event families

  | Event                                | Measurements                   |
  |--------------------------------------|--------------------------------|
  | `[:req_llm, :request, :start]`       | `system_time`                  |
  | `[:req_llm, :request, :retry]`       | `duration`, `system_time`      |
  | `[:req_llm, :request, :stop]`        | `duration`, `system_time`      |
  | `[:req_llm, :request, :exception]`   | `duration`, `system_time`      |
  | `[:req_llm, :reasoning, :start]`     | `system_time`                  |
  | `[:req_llm, :reasoning, :update]`    | `system_time`                  |
  | `[:req_llm, :reasoning, :stop]`      | `duration`, `system_time`      |
  | `[:req_llm, :token_usage]`           | token + cost counters          |
  | `[:req_llm, :tool_call_args_lost]`   | `count`                        |

  `duration` is in native monotonic time units — convert with
  `System.convert_time_unit/3` if you want milliseconds.

  ## Request metadata

  All request lifecycle events carry the same base metadata map: `request_id`,
  `operation`, `mode`, `provider`, `model`, `transport`, `reasoning`,
  `request_summary`, `response_summary`, `http_status`, `finish_reason`,
  `usage`, `request_options`, `server`, `request_started_system_time`.
  Streaming requests additionally carry `streaming`. The full shape and a worked
  example live in the [Telemetry guide](https://hexdocs.pm/req_llm/telemetry.html).

  Reasoning events never include raw thinking text — they are metadata-only
  even with payload capture enabled.

  ## Payload modes

  Default is metadata-only. Opt into raw payloads globally or per call:

      config :req_llm, telemetry: [payloads: :raw]

      ReqLLM.generate_text(model, prompt, telemetry: [payloads: :raw])

  Raw payloads are still sanitized — reasoning text is redacted, binary parts
  are summarized by byte size and media type, embeddings report vector counts
  rather than vectors. Use with care in multi-tenant systems.

  ## Token usage compatibility

  `[:req_llm, :token_usage]` remains available for existing consumers and now
  fires for streaming as well as non-streaming requests. For new integrations,
  prefer `[:req_llm, :request, :stop]` — it includes duration, finish reason,
  summaries, and normalized reasoning metadata alongside usage.

  ## See also

  - [Telemetry guide](https://hexdocs.pm/req_llm/telemetry.html) — full event
    shapes, reasoning normalization, payload capture, attach examples
  - [V1 telemetry contract](https://hexdocs.pm/req_llm/telemetry-contract.html) —
    stability, units, redaction, and complete event inventory
  - `ReqLLM.OpenTelemetry` — the auto-attached GenAI client span bridge
  - `ReqLLM.Telemetry.OpenTelemetry` — dependency-free OTel mapper
  """

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.RerankResponse
  alias ReqLLM.Response
  alias ReqLLM.Tool

  import ReqLLM.Telemetry.Reasoning,
    only: [
      requested_reasoning: 4,
      disable_effective_reasoning: 1,
      effective_reasoning: 4,
      fetch_value: 2,
      fetch_value: 3
    ]

  @request_context_key :req_llm_telemetry
  @token_usage_event [:req_llm, :token_usage]
  @request_start_event [:req_llm, :request, :start]
  @request_retry_event [:req_llm, :request, :retry]
  @request_stop_event [:req_llm, :request, :stop]
  @request_exception_event [:req_llm, :request, :exception]
  @reasoning_start_event [:req_llm, :reasoning, :start]
  @reasoning_update_event [:req_llm, :reasoning, :update]
  @reasoning_stop_event [:req_llm, :reasoning, :stop]
  @tool_call_args_lost_event [:req_llm, :tool_call_args_lost]

  @stable_events [
    @request_start_event,
    @request_stop_event,
    @request_exception_event,
    @token_usage_event
  ]

  @experimental_events [
    @request_retry_event,
    @reasoning_start_event,
    @reasoning_update_event,
    @reasoning_stop_event,
    @tool_call_args_lost_event
  ]

  @events @stable_events ++ @experimental_events

  @type payload_mode :: :none | :raw
  @type lifecycle_mode :: :sync | :stream
  @type transport :: :req | :finch | :websocket | :in_process
  @type reasoning_contract ::
          :openai_effort
          | :openai_or_thinking
          | :anthropic_thinking
          | :platform_anthropic
          | :google_budget
          | :alibaba_thinking
          | :thinking_toggle
          | :zenmux_reasoning
          | :unsupported

  @type context :: %{
          request_id: String.t(),
          model: LLMDB.Model.t(),
          operation: atom(),
          mode: lifecycle_mode(),
          transport: transport(),
          payload_mode: payload_mode(),
          reasoning_contract: reasoning_contract(),
          original_opts: keyword(),
          request_options: map(),
          extra_metadata: map() | nil,
          server: map(),
          request_summary: map(),
          request_payload: any(),
          request_started?: boolean(),
          request_stopped?: boolean(),
          started_at: integer() | nil,
          request_started_system_time: integer() | nil,
          first_chunk_at: integer() | nil,
          requested_reasoning: map(),
          effective_reasoning: map(),
          reasoning_started?: boolean(),
          reasoning_started_at: integer() | nil,
          reasoning_observation: map(),
          response_summary_state: map()
        }

  @doc """
  Returns every native telemetry event emitted by ReqLLM V1.

  Use `stable_events/0` when attaching a long-lived integration. The remaining
  events are included here so diagnostic tooling can attach without maintaining
  a duplicate inventory.
  """
  @spec events() :: [[atom()]]
  def events, do: @events

  @doc """
  Returns the V1 stable telemetry core.

  This includes request lifecycle events and the backwards-compatible token
  usage event. Stream first-output timing is carried by request lifecycle
  metadata rather than a separate event.
  """
  @spec stable_events() :: [[atom()]]
  def stable_events, do: @stable_events

  @doc """
  Returns events that remain available in V1 but whose detailed shape is
  experimental.
  """
  @spec experimental_events() :: [[atom()]]
  def experimental_events, do: @experimental_events

  @doc """
  Returns the private key used to store telemetry context on Req requests.
  """
  @spec request_context_key() :: atom()
  def request_context_key, do: @request_context_key

  @doc """
  Builds a telemetry context for a request lifecycle.
  """
  @spec new_context(LLMDB.Model.t(), keyword(), keyword()) :: context()
  def new_context(%LLMDB.Model{} = model, opts, extra \\ []) do
    operation = Keyword.get(extra, :operation, Keyword.get(opts, :operation, :chat))
    mode = Keyword.get(extra, :mode, :sync)
    transport = Keyword.get(extra, :transport, :req)

    reasoning_contract =
      Keyword.get(extra, :reasoning_contract, reasoning_contract_for(model, opts))

    payload_mode = payload_mode(opts)
    request_input = request_input(operation, opts)
    requested_reasoning = requested_reasoning(model, operation, opts, reasoning_contract)

    %{
      request_id: request_id(),
      model: model,
      operation: operation,
      mode: mode,
      transport: transport,
      payload_mode: payload_mode,
      reasoning_contract: reasoning_contract,
      original_opts: opts,
      request_options: ReqLLM.Telemetry.RequestOptions.extract(mode, opts),
      extra_metadata: extra_metadata(opts),
      server: %{},
      request_summary: summarize_request(operation, request_input),
      request_payload: request_payload(operation, request_input, payload_mode),
      request_started?: false,
      request_stopped?: false,
      started_at: nil,
      request_started_system_time: nil,
      first_chunk_at: nil,
      requested_reasoning: requested_reasoning,
      effective_reasoning: disable_effective_reasoning(requested_reasoning),
      reasoning_started?: false,
      reasoning_started_at: nil,
      reasoning_observation: new_reasoning_observation(),
      response_summary_state: new_response_summary_state(operation)
    }
  end

  @doc false
  @spec reasoning_contract_for(LLMDB.Model.t(), keyword(), any()) :: reasoning_contract()
  def reasoning_contract_for(%LLMDB.Model{} = model, opts \\ [], request_source \\ nil) do
    ReqLLM.Telemetry.Reasoning.contract_for(model, opts, request_source)
  end

  @doc """
  Emits request start telemetry and returns the updated context.
  """
  @spec start_request(context(), any()) :: context()
  def start_request(%{request_started?: true} = context, _request_source), do: context

  def start_request(context, request_source) do
    now = System.monotonic_time()
    started_system_time = System.system_time()
    measurement = %{system_time: started_system_time}

    reasoning_contract =
      reasoning_contract_for(context.model, context.original_opts, request_source)

    requested_reasoning =
      requested_reasoning(
        context.model,
        context.operation,
        context.original_opts,
        reasoning_contract
      )

    effective_reasoning =
      effective_reasoning(
        context.model,
        context.operation,
        request_source,
        reasoning_contract
      )

    context =
      context
      |> Map.put(:request_started?, true)
      |> Map.put(:started_at, now)
      |> Map.put(:request_started_system_time, started_system_time)
      |> Map.put(:reasoning_contract, reasoning_contract)
      |> Map.put(:requested_reasoning, requested_reasoning)
      |> Map.put(:effective_reasoning, effective_reasoning)
      |> merge_server(extract_server(request_source))

    :telemetry.execute(
      @request_start_event,
      measurement,
      request_metadata(context, %{
        http_status: nil,
        finish_reason: nil,
        usage: nil,
        response_summary: response_summary(context.response_summary_state, context.operation),
        response_payload: nil
      })
    )

    if reasoning_enabled?(context) do
      reasoning_measurement = %{system_time: System.system_time()}

      :telemetry.execute(
        @reasoning_start_event,
        reasoning_measurement,
        reasoning_metadata(context, %{milestone: :request_started})
      )

      context
      |> Map.put(:reasoning_started?, true)
      |> Map.put(:reasoning_started_at, now)
    else
      context
    end
  end

  @doc false
  @spec retry_request(context() | nil, map()) :: :ok
  def retry_request(nil, _retry), do: :ok

  def retry_request(context, retry) do
    duration = Map.get(retry, :duration, 0)

    metadata =
      context
      |> request_metadata(%{
        http_status: Map.get(retry, :http_status),
        finish_reason: nil,
        usage: nil,
        response_summary: response_summary(context.response_summary_state, context.operation),
        response_payload: nil
      })
      |> Map.put(:retry, Map.delete(retry, :duration))

    :telemetry.execute(
      @request_retry_event,
      %{duration: duration, system_time: System.system_time()},
      metadata
    )

    :ok
  end

  @doc """
  Folds a streaming chunk into the telemetry context and emits milestone
  reasoning events when applicable.

  Called by ReqLLM's streaming pipeline (`ReqLLM.StreamServer`) for every
  chunk produced during a streaming request. Returns an updated context
  with:

  - `first_chunk_at` set to `System.monotonic_time/0` on the first non-empty
    content chunk or first tool call — this feeds
    `streaming.time_to_first_chunk` on the request lifecycle metadata and
    `gen_ai.client.operation.time_to_first_chunk` on the OpenTelemetry
    bridge.
  - `response_summary` counters incremented for text bytes, thinking bytes,
    tool calls, etc.
  - A `[:req_llm, :reasoning, :update]` event emitted with
    `milestone: :content_started` the first time a reasoning chunk is
    observed.

  Hosts integrating against the low-level streaming API (`ReqLLM.Streaming`)
  do not normally call this directly — ReqLLM threads it through the
  streaming pipeline. The high-level `stream_text/3` / `stream_object/4`
  APIs use it transparently.
  """
  @spec observe_stream_chunk(context(), ReqLLM.StreamChunk.t()) :: context()
  def observe_stream_chunk(context, %ReqLLM.StreamChunk{} = chunk) do
    context
    |> maybe_mark_first_chunk(chunk)
    |> update_response_summary_state(chunk)
    |> observe_stream_chunk_reasoning(chunk)
  end

  defp maybe_mark_first_chunk(%{first_chunk_at: at} = context, _chunk) when not is_nil(at),
    do: context

  defp maybe_mark_first_chunk(context, %ReqLLM.StreamChunk{type: :content, text: text})
       when is_binary(text) and text != "" do
    %{context | first_chunk_at: System.monotonic_time()}
  end

  defp maybe_mark_first_chunk(context, %ReqLLM.StreamChunk{type: :tool_call}) do
    %{context | first_chunk_at: System.monotonic_time()}
  end

  defp maybe_mark_first_chunk(context, _chunk), do: context

  @doc """
  Observes a terminal response and updates response and reasoning state.
  """
  def observe_response(context, %Req.Response{body: body} = response) do
    usage = usage_from_response(response)
    response_summary = summarize_response(context.operation, body)

    context
    |> Map.put(
      :response_summary_state,
      merge_response_summary(context.response_summary_state, response_summary)
    )
    |> observe_reasoning_usage(usage || usage_from_response(body))
    |> observe_reasoning_from_response(body)
  end

  @spec observe_response(context(), any()) :: context()
  def observe_response(context, response) do
    usage = usage_from_response(response)
    response_summary = summarize_response(context.operation, response)

    context
    |> Map.put(
      :response_summary_state,
      merge_response_summary(context.response_summary_state, response_summary)
    )
    |> observe_reasoning_usage(usage)
    |> observe_reasoning_from_response(response)
  end

  @doc """
  Emits request stop telemetry and returns the updated context.
  """
  @spec stop_request(context(), any(), keyword()) :: context()
  def stop_request(context, response, opts \\ [])

  def stop_request(%{request_stopped?: true} = context, _response, _opts), do: context

  def stop_request(context, response, opts) do
    context = ensure_started(context, context.original_opts)
    context = observe_response(context, response)

    finish_reason =
      Keyword.get(opts, :finish_reason) ||
        finish_reason_from_response(response) ||
        finish_reason_from_state(context.response_summary_state) ||
        :unknown

    http_status = Keyword.get(opts, :http_status) || http_status_from_response(response)
    usage = Keyword.get(opts, :usage) || usage_from_response(response)
    response_summary = response_summary(context.response_summary_state, context.operation)
    response_payload = response_payload(context.operation, response, context.payload_mode)

    :telemetry.execute(
      @request_stop_event,
      stop_measurements(context),
      request_metadata(context, %{
        http_status: http_status,
        finish_reason: finish_reason,
        usage: usage,
        response_summary: response_summary,
        response_payload: response_payload,
        builtin_tool_timing: Keyword.get(opts, :builtin_tool_timing)
      })
    )

    maybe_emit_reasoning_stop(context, finish_reason)

    if Keyword.get(opts, :emit_token_usage?, false) do
      emit_token_usage(context.model, usage,
        request_id: context.request_id,
        operation: context.operation,
        mode: context.mode,
        provider: context.model.provider,
        transport: context.transport
      )
    end

    %{context | request_stopped?: true}
  end

  @doc """
  Emits request exception telemetry and returns the updated context.
  """
  @spec exception_request(context(), Exception.t() | term(), keyword()) :: context()
  def exception_request(context, error, opts \\ [])

  def exception_request(%{request_stopped?: true} = context, _error, _opts), do: context

  def exception_request(context, error, opts) do
    context = ensure_started(context, context.original_opts)
    usage = Keyword.get(opts, :usage)

    context =
      context
      |> observe_error_reasoning(error)
      |> observe_reasoning_usage(usage)

    :telemetry.execute(
      @request_exception_event,
      stop_measurements(context),
      request_metadata(context, %{
        http_status: Keyword.get(opts, :http_status) || http_status_from_error(error),
        finish_reason: :error,
        usage: usage,
        response_summary: response_summary(context.response_summary_state, context.operation),
        response_payload: nil,
        builtin_tool_timing: Keyword.get(opts, :builtin_tool_timing),
        error: error
      })
    )

    maybe_emit_reasoning_stop(context, :error)

    if Keyword.get(opts, :emit_token_usage?, false) do
      emit_token_usage(context.model, usage,
        request_id: context.request_id,
        operation: context.operation,
        mode: context.mode,
        provider: context.model.provider,
        transport: context.transport
      )
    end

    %{context | request_stopped?: true}
  end

  @doc """
  Emits the compatibility token usage event.
  """
  @spec emit_token_usage(LLMDB.Model.t(), map() | nil, keyword()) :: :ok
  def emit_token_usage(model, usage, metadata \\ [])

  def emit_token_usage(_model, nil, _metadata), do: :ok

  def emit_token_usage(%LLMDB.Model{} = model, usage, metadata) when is_list(metadata) do
    measurements = token_usage_measurements(usage)

    :telemetry.execute(
      @token_usage_event,
      measurements,
      %{
        model: model,
        request_id: metadata[:request_id],
        operation: metadata[:operation],
        mode: metadata[:mode],
        provider: metadata[:provider] || model.provider,
        transport: metadata[:transport]
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
    )
  end

  @doc """
  Reads telemetry context from a Req request.
  """
  @spec request_context(Req.Request.t()) :: context() | nil
  def request_context(%Req.Request{private: private}) do
    private[@request_context_key]
  end

  @doc """
  Stores telemetry context in a Req request.
  """
  @spec put_request_context(Req.Request.t(), context()) :: Req.Request.t()
  def put_request_context(%Req.Request{} = request, context) do
    request
    |> Req.Request.put_private(@request_context_key, context)
    |> Req.Request.put_private(:req_llm_request_id, context.request_id)
  end

  @doc false
  @spec put_evaluation_question_count(Req.Request.t(), non_neg_integer()) :: Req.Request.t()
  def put_evaluation_question_count(%Req.Request{} = request, count) do
    case request_context(request) do
      %{operation: :evaluate, request_summary: summary} = context ->
        put_request_context(request, %{
          context
          | request_summary: Map.put(summary, :question_count, count)
        })

      _ ->
        request
    end
  end

  @doc """
  Stores telemetry context in a Req response private map.
  """
  @spec put_response_context(Req.Response.t(), context()) :: Req.Response.t()
  def put_response_context(%Req.Response{} = response, context) do
    req_llm_private =
      response.private
      |> Map.get(:req_llm, %{})
      |> Map.put(:request_id, context.request_id)
      |> Map.put(:telemetry, context)

    %{response | private: Map.put(response.private, :req_llm, req_llm_private)}
  end

  @doc """
  Extracts token usage metadata from a Req response private map.
  """
  @spec usage_from_response(any()) :: map() | nil
  def usage_from_response(%Req.Response{private: private}) do
    get_in(private, [:req_llm, :usage])
  end

  def usage_from_response(%Response{usage: usage}) when is_map(usage), do: usage
  def usage_from_response(%{usage: usage}) when is_map(usage), do: usage
  def usage_from_response(_), do: nil

  @doc """
  Returns the normalized request metadata map for request lifecycle events.
  """
  @spec request_metadata(context(), map()) :: map()
  def request_metadata(context, extra) do
    base = %{
      request_id: context.request_id,
      operation: context.operation,
      mode: context.mode,
      provider: context.model.provider,
      model: context.model,
      transport: context.transport,
      reasoning: reasoning_snapshot(context),
      request_options: context.request_options,
      server: context.server,
      request_started_system_time: context.request_started_system_time,
      request_summary: context.request_summary,
      response_summary: extra[:response_summary],
      http_status: extra[:http_status],
      finish_reason: extra[:finish_reason],
      usage: extra[:usage]
    }

    base
    |> maybe_put(:streaming, streaming_snapshot(context), context.mode == :stream)
    |> maybe_put(:request_payload, context.request_payload, include_payloads?(context))
    |> maybe_put(:response_payload, extra[:response_payload], include_payloads?(context))
    |> maybe_put(:error, extra[:error], not is_nil(extra[:error]))
    |> maybe_put(:extra_metadata, context.extra_metadata)
    |> maybe_put(
      :builtin_tool_timing,
      extra[:builtin_tool_timing],
      include_builtin_tool_timing?(extra[:builtin_tool_timing])
    )
  end

  defp include_builtin_tool_timing?(timing) when is_map(timing), do: map_size(timing) > 0
  defp include_builtin_tool_timing?(_timing), do: false

  defp streaming_snapshot(%{
         mode: :stream,
         started_at: started_at,
         first_chunk_at: first_chunk_at
       })
       when is_integer(started_at) and is_integer(first_chunk_at) do
    %{
      first_chunk_at: first_chunk_at,
      time_to_first_chunk: first_chunk_at - started_at
    }
  end

  defp streaming_snapshot(%{mode: :stream, first_chunk_at: first_chunk_at}) do
    %{first_chunk_at: first_chunk_at, time_to_first_chunk: nil}
  end

  defp streaming_snapshot(_context), do: nil

  @doc """
  Returns the normalized metadata map for reasoning lifecycle events.
  """
  @spec reasoning_metadata(context(), map()) :: map()
  def reasoning_metadata(context, extra \\ %{}) do
    %{
      request_id: context.request_id,
      operation: context.operation,
      mode: context.mode,
      provider: context.model.provider,
      model: context.model,
      transport: context.transport,
      reasoning: reasoning_snapshot(context)
    }
    |> maybe_put(:milestone, extra[:milestone], not is_nil(extra[:milestone]))
  end

  defp request_id do
    System.unique_integer([:positive, :monotonic])
    |> Integer.to_string()
  end

  defp payload_mode(opts) do
    case Keyword.fetch(opts, :telemetry) do
      {:ok, value} ->
        Map.get(parse_telemetry_opt(value), :payloads, :none)

      :error ->
        :req_llm
        |> Application.get_env(:telemetry, [])
        |> parse_telemetry_opt()
        |> Map.get(:payloads, :none)
    end
  end

  defp extra_metadata(opts) do
    case Keyword.fetch(opts, :telemetry) do
      {:ok, value} -> Map.get(parse_telemetry_opt(value), :extra_metadata)
      :error -> nil
    end
  end

  defp parse_telemetry_opt(opts) when is_list(opts), do: parse_telemetry_opt(Map.new(opts))

  defp parse_telemetry_opt(opts) when is_map(opts) do
    %{
      payloads: parse_payload_mode(Map.get(opts, :payloads, Map.get(opts, "payloads"))),
      conversation_id: Map.get(opts, :conversation_id, Map.get(opts, "conversation_id")),
      extra_metadata:
        parse_extra_metadata(Map.get(opts, :extra_metadata, Map.get(opts, "extra_metadata")))
    }
  end

  defp parse_telemetry_opt(_), do: %{payloads: :none, conversation_id: nil, extra_metadata: nil}

  defp parse_payload_mode(:raw), do: :raw
  defp parse_payload_mode("raw"), do: :raw
  defp parse_payload_mode(_), do: :none

  defp parse_extra_metadata(extra_metadata) when is_map(extra_metadata), do: extra_metadata
  defp parse_extra_metadata(_), do: nil

  defp request_input(:embedding, opts) do
    opts[:text]
  end

  defp request_input(:rerank, opts) do
    %{
      query: opts[:query],
      documents: opts[:documents]
    }
  end

  defp request_input(:speech, opts) do
    %{
      text: opts[:text],
      voice: opts[:voice],
      output_format: opts[:output_format],
      language: opts[:language]
    }
  end

  defp request_input(:transcription, opts) do
    %{
      audio_bytes: opts[:audio_bytes],
      media_type: opts[:media_type],
      language: opts[:language]
    }
  end

  defp request_input(:ocr, opts) do
    %{
      document_bytes: opts[:ocr_document_bytes],
      document_type: opts[:ocr_document_type],
      include_images: opts[:ocr_include_images],
      page_count: opts[:ocr_page_count]
    }
  end

  defp request_input(_operation, opts) do
    opts[:context] || opts[:messages] || opts[:text]
  end

  defp extract_server(source), do: ReqLLM.Telemetry.RequestSource.server(source)

  defp merge_server(context, %{} = new) when map_size(new) > 0 do
    Map.put(context, :server, new)
  end

  defp merge_server(context, _empty) do
    Map.put_new(context, :server, %{})
  end

  @doc """
  Pre-populates `context.server` from a request source that `start_request`
  cannot read directly (e.g. an HTTPContext for streaming flows). Has no
  effect if the source yields no server info.
  """
  @spec put_server_from_source(context(), any()) :: context()
  def put_server_from_source(context, source) do
    case extract_server(source) do
      server when map_size(server) > 0 -> Map.put(context, :server, server)
      _ -> context
    end
  end

  defp summarize_request(operation, %Context{} = context)
       when operation in [:chat, :object, :image] do
    context_summary(context)
  end

  defp summarize_request(:embedding, input) do
    inputs = List.wrap(input)

    %{
      input_count: length(inputs),
      input_bytes: Enum.reduce(inputs, 0, &(&2 + embedding_input_bytes(&1)))
    }
  end

  defp summarize_request(:rerank, input) when is_map(input) do
    documents = List.wrap(Map.get(input, :documents))
    query = to_string(Map.get(input, :query, ""))

    %{
      document_count: length(documents),
      query_bytes: byte_size(query),
      document_bytes: Enum.reduce(documents, 0, &(&2 + byte_size(&1)))
    }
  end

  defp summarize_request(:speech, input) when is_map(input) do
    %{
      text_bytes: byte_size(to_string(Map.get(input, :text, ""))),
      voice: Map.get(input, :voice),
      output_format: Map.get(input, :output_format),
      language: Map.get(input, :language)
    }
  end

  defp summarize_request(:transcription, input) when is_map(input) do
    %{
      audio_bytes: Map.get(input, :audio_bytes),
      media_type: Map.get(input, :media_type),
      language: Map.get(input, :language)
    }
  end

  defp summarize_request(:ocr, input) when is_map(input), do: input

  defp summarize_request(_operation, input) when is_binary(input) do
    %{text_bytes: byte_size(input)}
  end

  defp summarize_request(_operation, _input), do: %{}

  defp context_summary(%Context{} = context) do
    messages = Context.to_list(context)

    Enum.reduce(
      messages,
      %{message_count: length(messages), text_bytes: 0, image_part_count: 0, tool_call_count: 0},
      fn
        %Message{} = message, acc ->
          content_acc =
            Enum.reduce(message.content, acc, fn part, inner_acc ->
              case part.type do
                :text ->
                  Map.update!(
                    inner_acc,
                    :text_bytes,
                    &(&1 + byte_size(to_string(part.text || "")))
                  )

                :image ->
                  Map.update!(inner_acc, :image_part_count, &(&1 + 1))

                :image_url ->
                  Map.update!(inner_acc, :image_part_count, &(&1 + 1))

                _ ->
                  inner_acc
              end
            end)

          tool_count = length(message.tool_calls || [])
          Map.update!(content_acc, :tool_call_count, &(&1 + tool_count))

        _, acc ->
          acc
      end
    )
  end

  defp embedding_input_bytes(%ContentPart{text: text}) when is_binary(text), do: byte_size(text)

  defp embedding_input_bytes(%ContentPart{data: data}) when is_binary(data),
    do: byte_size(data)

  defp embedding_input_bytes(%ContentPart{}), do: 0

  defp embedding_input_bytes(parts) when is_list(parts) do
    if Enum.any?(parts, &is_struct(&1, ContentPart)) do
      Enum.reduce(parts, 0, &(&2 + embedding_input_bytes(&1)))
    else
      byte_size(to_string(parts))
    end
  end

  defp embedding_input_bytes(input), do: byte_size(to_string(input))

  defp request_payload(_operation, _request_input, :none), do: nil

  defp request_payload(operation, %Context{} = context, :raw)
       when operation in [:chat, :object, :image] do
    sanitize_context(context)
  end

  defp request_payload(:embedding, input, :raw) do
    %{input: input |> List.wrap() |> sanitize_generic_payload()}
  end

  defp request_payload(:rerank, input, :raw) when is_map(input) do
    %{
      query: Map.get(input, :query),
      documents: List.wrap(Map.get(input, :documents))
    }
  end

  defp request_payload(:speech, input, :raw) when is_map(input) do
    input
    |> Map.take([:text, :voice, :output_format, :language])
  end

  defp request_payload(:transcription, input, :raw) when is_map(input) do
    input
    |> Map.take([:audio_bytes, :media_type, :language])
  end

  defp request_payload(:ocr, input, :raw) when is_map(input), do: input

  defp request_payload(_operation, input, :raw), do: sanitize_generic_payload(input)

  defp response_payload(_operation, _response, :none), do: nil

  defp response_payload(operation, %Req.Response{body: body}, :raw) do
    response_payload(operation, body, :raw)
  end

  defp response_payload(_operation, %Response{} = response, :raw) do
    sanitize_response(response)
  end

  defp response_payload(:transcription, %ReqLLM.Transcription.Result{} = result, :raw) do
    %{
      text: result.text,
      segments: result.segments,
      language: result.language,
      duration_in_seconds: result.duration_in_seconds
    }
  end

  defp response_payload(:speech, %ReqLLM.Speech.Result{} = result, :raw) do
    %{
      audio_bytes: byte_size(result.audio),
      media_type: result.media_type,
      format: result.format,
      duration_in_seconds: result.duration_in_seconds
    }
  end

  defp response_payload(:speech, audio, :raw) when is_binary(audio) do
    %{audio_bytes: byte_size(audio)}
  end

  defp response_payload(:embedding, body, :raw) when is_map(body) do
    %{
      vector_count: embedding_vector_count(body),
      dimensions: embedding_dimensions(body)
    }
  end

  defp response_payload(:transcription, body, :raw) when is_map(body) do
    summarize_transcription_map(body)
  end

  defp response_payload(_operation, body, :raw), do: sanitize_generic_payload(body)

  defp sanitize_context(%Context{} = context) do
    %{
      messages: Enum.map(Context.to_list(context), &sanitize_message/1),
      tools: Enum.map(List.wrap(Context.tools(context)), &sanitize_tool/1)
    }
  end

  defp sanitize_context(nil), do: nil

  defp sanitize_response(%Response{} = response) do
    %{
      id: response.id,
      model: response.model,
      context: sanitize_context(response.context),
      message: sanitize_message(response.message),
      object: response.object,
      stream?: response.stream?,
      usage: response.usage,
      finish_reason: response.finish_reason,
      provider_meta: sanitize_generic_payload(response.provider_meta),
      error: response.error
    }
  end

  defp sanitize_message(nil), do: nil

  defp sanitize_message(%Message{} = message) do
    %{
      role: message.role,
      content: Enum.map(message.content, &sanitize_content_part/1),
      name: message.name,
      tool_call_id: message.tool_call_id,
      tool_calls: message.tool_calls,
      metadata: sanitize_generic_payload(message.metadata),
      reasoning_details: sanitize_reasoning_details(message.reasoning_details)
    }
  end

  defp sanitize_message(other), do: other

  defp sanitize_tool(%Tool{} = tool) do
    %{
      name: tool.name,
      description: tool.description,
      strict: tool.strict,
      parameter_schema: sanitize_tool_schema(tool.parameter_schema)
    }
  end

  defp sanitize_tool(%{name: name, description: description} = tool) do
    %{
      name: name,
      description: description,
      strict: Map.get(tool, :strict, false),
      parameter_schema:
        sanitize_tool_schema(Map.get(tool, :parameter_schema) || Map.get(tool, :input_schema))
    }
  end

  defp sanitize_tool(tool), do: tool

  defp sanitize_tool_schema(schema) when is_struct(schema) do
    schema
    |> Map.from_struct()
    |> sanitize_tool_schema()
  end

  defp sanitize_tool_schema(schema) when is_list(schema) do
    if Keyword.keyword?(schema) do
      Map.new(schema, fn {key, value} -> {key, sanitize_tool_schema(value)} end)
    else
      Enum.map(schema, &sanitize_tool_schema/1)
    end
  end

  defp sanitize_tool_schema(schema) when is_map(schema) do
    Map.new(schema, fn {key, value} -> {key, sanitize_tool_schema(value)} end)
  end

  defp sanitize_tool_schema(schema), do: schema

  defp sanitize_generic_payload(%Response{} = response), do: sanitize_response(response)
  defp sanitize_generic_payload(%Context{} = context), do: sanitize_context(context)
  defp sanitize_generic_payload(%Message{} = message), do: sanitize_message(message)
  defp sanitize_generic_payload(%Tool{} = tool), do: sanitize_tool(tool)
  defp sanitize_generic_payload(%ContentPart{} = part), do: sanitize_content_part(part)

  defp sanitize_generic_payload(value) when is_struct(value) do
    value
    |> Map.from_struct()
    |> sanitize_generic_payload()
  end

  defp sanitize_generic_payload(value) when is_map(value) do
    type = Map.get(value, :type) || Map.get(value, "type")

    if reasoning_payload?(value, type) do
      sanitize_reasoning(value)
    else
      Map.new(value, fn
        {key, entry} when key in [:reasoning_details, "reasoning_details"] ->
          {key, sanitize_reasoning_details(entry)}

        {key, entry}
        when key in [
               :thinking,
               "thinking",
               :reasoning,
               "reasoning",
               :reasoning_content,
               "reasoning_content"
             ] ->
          {key, sanitize_reasoning_field(entry)}

        {key, entry} ->
          {key, sanitize_generic_payload(entry)}
      end)
    end
  end

  defp sanitize_generic_payload(value) when is_list(value) do
    Enum.map(value, &sanitize_generic_payload/1)
  end

  defp sanitize_generic_payload(value) when is_binary(value) do
    if String.valid?(value) do
      value
    else
      %{bytes: byte_size(value)}
    end
  end

  defp sanitize_generic_payload(value), do: value

  defp reasoning_payload?(value, type) do
    type in [
      :thinking,
      :thinking_delta,
      :reasoning,
      :reasoning_text,
      :summary_text,
      "thinking",
      "thinking_delta",
      "reasoning",
      "reasoning_text",
      "summary_text",
      "reasoning.text",
      "reasoning.summary",
      "reasoning.encrypted"
    ] or Map.get(value, :thought) == true or Map.get(value, "thought") == true
  end

  defp sanitize_reasoning_field(entry), do: sanitize_reasoning(entry)

  defp sanitize_content_part(%ContentPart{type: :thinking} = part),
    do: part |> Map.from_struct() |> sanitize_reasoning()

  defp sanitize_content_part(%{type: :thinking} = part), do: sanitize_reasoning(part)

  defp sanitize_content_part(%ContentPart{type: :provider_block} = part) do
    part |> Map.from_struct() |> sanitize_generic_payload()
  end

  defp sanitize_content_part(%ContentPart{type: :image} = part) do
    %{
      type: :image,
      media_type: part.media_type,
      bytes: binary_size_or_nil(part.data),
      metadata: part.metadata
    }
  end

  defp sanitize_content_part(%ContentPart{type: type, url: url} = part)
       when type in [:image_url, :video_url] and is_binary(url) do
    case data_url_summary(url) do
      {:ok, media_type, bytes} ->
        %{type: type, media_type: media_type, bytes: bytes, metadata: part.metadata}

      :error ->
        part |> Map.from_struct() |> sanitize_generic_payload()
    end
  end

  defp sanitize_content_part(%ContentPart{type: :file} = part) do
    ReqLLM.ProviderFileReference.sanitize_content_part(part)
  end

  defp sanitize_content_part(%{type: :image} = part) when is_map(part) do
    %{
      type: part.type,
      media_type: part[:media_type],
      bytes: binary_size_or_nil(part[:data]),
      metadata: Map.get(part, :metadata, %{})
    }
  end

  defp sanitize_content_part(%{type: :file} = part) when is_map(part) do
    %{
      type: Map.get(part, :type) || Map.get(part, "type"),
      file_id: Map.get(part, :file_id) || Map.get(part, "file_id"),
      filename: Map.get(part, :filename) || Map.get(part, "filename"),
      media_type: Map.get(part, :media_type) || Map.get(part, "media_type"),
      bytes: binary_size_or_nil(Map.get(part, :data) || Map.get(part, "data")),
      metadata: Map.get(part, :metadata) || Map.get(part, "metadata", %{})
    }
  end

  defp sanitize_content_part(part) when is_struct(part) do
    part |> Map.from_struct() |> sanitize_generic_payload()
  end

  defp sanitize_content_part(part), do: sanitize_generic_payload(part)

  # The media type and decoded size of a data URL, without its bytes. URI
  # schemes are case-insensitive, and URL parsers skip leading spaces and
  # control characters.
  defp data_url_summary(url) do
    case Regex.run(~r/\A[\x00-\x20]*data:/i, url, return: :index) do
      [{0, scheme_end}] ->
        case url
             |> binary_part(scheme_end, byte_size(url) - scheme_end)
             |> String.split(",", parts: 2) do
          [meta, data] ->
            [media_type | params] = String.split(meta, ";")
            base64? = Enum.any?(params, &(String.downcase(&1) == "base64"))
            {:ok, blank_to_nil(media_type), data_url_bytes(data, base64?)}

          [_meta] ->
            {:ok, nil, nil}
        end

      nil ->
        :error
    end
  end

  defp data_url_bytes(data, true = _base64?),
    do: div(byte_size(String.trim_trailing(data, "=")) * 3, 4)

  defp data_url_bytes(data, false = _base64?),
    do: byte_size(data) - 2 * length(:binary.matches(data, "%"))

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp binary_size_or_nil(nil), do: nil
  defp binary_size_or_nil(data) when is_binary(data), do: byte_size(data)
  defp binary_size_or_nil(data) when is_list(data), do: IO.iodata_length(data)
  defp binary_size_or_nil(_data), do: nil

  defp sanitize_reasoning_details(nil), do: nil

  defp sanitize_reasoning_details(details) when is_list(details),
    do: Enum.map(details, &sanitize_reasoning/1)

  defp sanitize_reasoning_details(details), do: sanitize_reasoning(details)

  defp sanitize_reasoning(value) when is_struct(value),
    do: value |> Map.from_struct() |> sanitize_reasoning()

  defp sanitize_reasoning(value) when is_map(value) do
    value
    |> Map.take([
      :type,
      :id,
      :provider,
      :format,
      :index,
      :encrypted?,
      "type",
      "id",
      "provider",
      "format",
      "index",
      "encrypted?"
    ])
    |> Map.merge(%{text: nil, redacted?: true, text_bytes: reasoning_text_bytes(value)})
  end

  defp sanitize_reasoning(value),
    do: %{text: nil, redacted?: true, text_bytes: reasoning_text_bytes(value)}

  defp reasoning_text_bytes(value) when is_binary(value), do: byte_size(value)

  defp reasoning_text_bytes(value) when is_struct(value),
    do: value |> Map.from_struct() |> reasoning_text_bytes()

  defp reasoning_text_bytes(value) when is_map(value) do
    direct =
      [:text, :thinking, :reasoning_content, "text", "thinking", "reasoning_content"]
      |> Enum.map(&reasoning_text_bytes(Map.get(value, &1)))
      |> Enum.sum()

    nested =
      [:summary, :content, :provider_data, "summary", "content", "provider_data"]
      |> Enum.map(&reasoning_text_bytes(Map.get(value, &1)))
      |> Enum.sum()

    max(direct, nested)
  end

  defp reasoning_text_bytes(value) when is_list(value),
    do: value |> Enum.map(&reasoning_text_bytes/1) |> Enum.sum()

  defp reasoning_text_bytes(_value), do: 0

  defp summarize_response(operation, %Response{} = response) do
    summary = %{
      text_bytes: byte_size(Response.text(response) || ""),
      thinking_bytes: byte_size(Response.thinking(response) || ""),
      tool_call_count: length(Response.tool_calls(response)),
      image_count: length(Response.images(response)),
      object?: is_map(response.object)
    }

    if operation == :evaluate and is_map(response.object),
      do: Map.put(summary, :answer_count, map_size(response.object)),
      else: summary
  end

  defp summarize_response(:embedding, body) when is_map(body) do
    %{
      vector_count: embedding_vector_count(body),
      dimensions: embedding_dimensions(body)
    }
  end

  defp summarize_response(:rerank, %RerankResponse{results: results}) do
    %{
      result_count: length(results),
      top_score: results |> List.first() |> then(&if &1, do: &1.relevance_score, else: nil)
    }
  end

  defp summarize_response(:transcription, %ReqLLM.Transcription.Result{} = result) do
    %{
      text_bytes: byte_size(result.text || ""),
      segment_count: length(result.segments || []),
      duration_in_seconds: result.duration_in_seconds
    }
  end

  defp summarize_response(:transcription, body) when is_map(body) do
    summarize_transcription_map(body)
  end

  defp summarize_response(:speech, %ReqLLM.Speech.Result{} = result) do
    %{
      audio_bytes: byte_size(result.audio || <<>>),
      media_type: result.media_type,
      format: result.format,
      duration_in_seconds: result.duration_in_seconds
    }
  end

  defp summarize_response(:speech, audio) when is_binary(audio) do
    %{audio_bytes: byte_size(audio)}
  end

  defp summarize_response(:ocr, body) when is_map(body) do
    pages = List.wrap(fetch_value(body, :pages))

    %{
      page_count: length(pages),
      text_bytes:
        Enum.reduce(pages, 0, fn page, total ->
          total + byte_size(to_string(fetch_value(page, :markdown) || ""))
        end),
      image_count:
        Enum.reduce(pages, 0, fn page, total ->
          total + length(List.wrap(fetch_value(page, :images)))
        end)
    }
  end

  defp summarize_response(_operation, _response), do: %{}

  defp summarize_transcription_map(body) do
    %{
      text_bytes: byte_size(to_string(fetch_value(body, :text) || "")),
      segment_count: length(fetch_value(body, :segments) || []),
      duration_in_seconds:
        fetch_value(body, :duration_in_seconds) || fetch_value(body, :duration) ||
          fetch_value(body, :audio_duration)
    }
  end

  defp embedding_vector_count(%{"data" => data}) when is_list(data), do: length(data)
  defp embedding_vector_count(%{data: data}) when is_list(data), do: length(data)
  defp embedding_vector_count(_), do: nil

  defp embedding_dimensions(%{"data" => [%{"embedding" => embedding} | _]})
       when is_list(embedding) do
    length(embedding)
  end

  defp embedding_dimensions(%{data: [%{embedding: embedding} | _]}) when is_list(embedding) do
    length(embedding)
  end

  defp embedding_dimensions(_), do: nil

  defp new_reasoning_observation do
    %{
      returned_content?: false,
      content_bytes: 0,
      reasoning_tokens: 0,
      details_available?: false,
      content_update_emitted?: false,
      details_update_emitted?: false,
      last_reasoning_tokens: nil
    }
  end

  defp new_response_summary_state(:chat) do
    %{text_bytes: 0, thinking_bytes: 0, tool_call_count: 0, image_count: 0, object?: false}
  end

  defp new_response_summary_state(:object) do
    %{text_bytes: 0, thinking_bytes: 0, tool_call_count: 0, image_count: 0, object?: false}
  end

  defp new_response_summary_state(:image) do
    %{text_bytes: 0, thinking_bytes: 0, tool_call_count: 0, image_count: 0, object?: false}
  end

  defp new_response_summary_state(:embedding), do: %{}
  defp new_response_summary_state(:rerank), do: %{}
  defp new_response_summary_state(:transcription), do: %{}
  defp new_response_summary_state(:speech), do: %{}
  defp new_response_summary_state(_), do: %{}

  defp reasoning_enabled?(context) do
    context.effective_reasoning[:supported?] and context.effective_reasoning[:effective?]
  end

  defp reasoning_snapshot(context) do
    requested = context.requested_reasoning
    effective = context.effective_reasoning
    observation = context.reasoning_observation

    %{
      supported?: requested[:supported?],
      requested?: requested[:requested?],
      effective?: effective[:effective?],
      requested_mode: requested[:requested_mode],
      requested_effort: requested[:requested_effort],
      requested_budget_tokens: requested[:requested_budget_tokens],
      effective_mode: effective[:effective_mode],
      effective_effort: effective[:effective_effort],
      effective_budget_tokens: effective[:effective_budget_tokens],
      returned_content?: observation[:returned_content?],
      reasoning_tokens: observation[:reasoning_tokens],
      content_bytes: observation[:content_bytes],
      channel: reasoning_channel(observation)
    }
  end

  defp reasoning_channel(%{returned_content?: true, reasoning_tokens: tokens}) when tokens > 0,
    do: :content_and_usage

  defp reasoning_channel(%{returned_content?: true}), do: :content_only
  defp reasoning_channel(%{reasoning_tokens: tokens}) when tokens > 0, do: :usage_only
  defp reasoning_channel(_), do: :none

  defp ensure_started(%{request_started?: true} = context, _request_source), do: context
  defp ensure_started(context, request_source), do: start_request(context, request_source)

  defp stop_measurements(%{started_at: nil}) do
    %{duration: 0, system_time: System.system_time()}
  end

  defp stop_measurements(context) do
    %{duration: System.monotonic_time() - context.started_at, system_time: System.system_time()}
  end

  defp maybe_emit_reasoning_stop(%{reasoning_started?: false}, _finish_reason), do: :ok

  defp maybe_emit_reasoning_stop(context, finish_reason) do
    duration =
      case context.reasoning_started_at do
        nil -> 0
        started_at -> System.monotonic_time() - started_at
      end

    :telemetry.execute(
      @reasoning_stop_event,
      %{duration: duration, system_time: System.system_time()},
      reasoning_metadata(context, %{milestone: finish_reason})
    )
  end

  defp observe_stream_chunk_reasoning(context, %ReqLLM.StreamChunk{
         type: :thinking,
         text: text,
         metadata: metadata
       }) do
    context
    |> observe_reasoning_content(text)
    |> observe_reasoning_details(metadata)
  end

  defp observe_stream_chunk_reasoning(context, %ReqLLM.StreamChunk{
         type: :meta,
         metadata: metadata
       }) do
    context
    |> observe_reasoning_usage(fetch_value(metadata, :usage))
    |> observe_reasoning_details(fetch_value(metadata, :reasoning_details))
  end

  defp observe_stream_chunk_reasoning(context, %ReqLLM.StreamChunk{metadata: metadata}) do
    observe_reasoning_details(context, metadata)
  end

  defp observe_reasoning_from_response(context, %Response{} = response) do
    context
    |> observe_reasoning_content(Response.thinking(response))
    |> observe_reasoning_usage(response.usage)
    |> observe_reasoning_details(response.message && response.message.reasoning_details)
  end

  defp observe_reasoning_from_response(context, %{reasoning_details: details})
       when not is_nil(details) do
    observe_reasoning_details(context, details)
  end

  defp observe_reasoning_from_response(context, _response), do: context

  defp observe_error_reasoning(context, %{response_body: response_body}) do
    observe_reasoning_from_response(context, response_body)
  end

  defp observe_error_reasoning(context, _error), do: context

  defp observe_reasoning_content(context, nil), do: context

  defp observe_reasoning_content(context, text) do
    bytes = byte_size(to_string(text))

    observation =
      context.reasoning_observation
      |> Map.update!(:content_bytes, &(&1 + bytes))
      |> Map.put(
        :returned_content?,
        bytes > 0 or context.reasoning_observation[:returned_content?]
      )

    context = %{context | reasoning_observation: observation}

    if reasoning_enabled?(context) and bytes > 0 and not observation[:content_update_emitted?] do
      :telemetry.execute(
        @reasoning_update_event,
        %{system_time: System.system_time()},
        reasoning_metadata(context, %{milestone: :content_started})
      )

      %{
        context
        | reasoning_observation:
            Map.put(context.reasoning_observation, :content_update_emitted?, true)
      }
    else
      context
    end
  end

  defp observe_reasoning_usage(context, nil), do: context

  defp observe_reasoning_usage(context, usage) do
    reasoning_tokens = extract_reasoning_tokens(usage)
    previous = context.reasoning_observation.last_reasoning_tokens

    observation =
      context.reasoning_observation
      |> Map.put(
        :reasoning_tokens,
        max(reasoning_tokens, context.reasoning_observation.reasoning_tokens)
      )
      |> Map.put(:last_reasoning_tokens, reasoning_tokens)

    context = %{context | reasoning_observation: observation}

    if reasoning_enabled?(context) and reasoning_tokens > 0 and reasoning_tokens != previous do
      :telemetry.execute(
        @reasoning_update_event,
        %{system_time: System.system_time()},
        reasoning_metadata(context, %{milestone: :usage_updated})
      )

      context
    else
      context
    end
  end

  defp observe_reasoning_details(context, nil), do: context

  defp observe_reasoning_details(context, details) do
    available? =
      case details do
        [] -> false
        %{} -> map_size(details) > 0
        _ -> true
      end

    observation =
      context.reasoning_observation
      |> Map.put(
        :details_available?,
        context.reasoning_observation[:details_available?] or available?
      )

    context = %{context | reasoning_observation: observation}

    if reasoning_enabled?(context) and available? and not observation[:details_update_emitted?] do
      :telemetry.execute(
        @reasoning_update_event,
        %{system_time: System.system_time()},
        reasoning_metadata(context, %{milestone: :details_available})
      )

      %{
        context
        | reasoning_observation:
            Map.put(context.reasoning_observation, :details_update_emitted?, true)
      }
    else
      context
    end
  end

  defp update_response_summary_state(context, %ReqLLM.StreamChunk{type: :content, text: text}) do
    update_in(
      context.response_summary_state.text_bytes,
      &((&1 || 0) + byte_size(to_string(text || "")))
    )
  end

  defp update_response_summary_state(context, %ReqLLM.StreamChunk{type: :thinking, text: text}) do
    update_in(
      context.response_summary_state.thinking_bytes,
      &((&1 || 0) + byte_size(to_string(text || "")))
    )
  end

  defp update_response_summary_state(context, %ReqLLM.StreamChunk{type: :tool_call}) do
    update_in(context.response_summary_state.tool_call_count, &((&1 || 0) + 1))
  end

  defp update_response_summary_state(
         context,
         %ReqLLM.StreamChunk{type: :content_part, metadata: %{stream_only?: true}}
       ),
       do: context

  defp update_response_summary_state(
         context,
         %ReqLLM.StreamChunk{
           type: :content_part,
           content_part: %ReqLLM.Message.ContentPart{type: part_type}
         }
       )
       when part_type in [:image, :image_url] do
    update_in(context.response_summary_state.image_count, &((&1 || 0) + 1))
  end

  defp update_response_summary_state(context, %ReqLLM.StreamChunk{type: :meta, metadata: metadata}) do
    finish_reason = finish_reason_from_response(metadata)

    context
    |> maybe_mark_stream_object(metadata)
    |> maybe_put_response_summary(:finish_reason, finish_reason)
  end

  defp update_response_summary_state(context, _chunk), do: context

  defp maybe_mark_stream_object(context, metadata) do
    if fetch_value(metadata, :structured_output) || fetch_value(metadata, :object) do
      maybe_put_response_summary(context, :object?, true)
    else
      context
    end
  end

  defp maybe_put_response_summary(context, _key, nil), do: context

  defp maybe_put_response_summary(context, key, value) do
    %{context | response_summary_state: Map.put(context.response_summary_state, key, value)}
  end

  defp response_summary(summary_state, _operation), do: summary_state || %{}

  defp merge_response_summary(existing, incoming) when map_size(incoming) == 0, do: existing
  defp merge_response_summary(existing, incoming), do: Map.merge(existing, incoming)

  defp finish_reason_from_state(summary_state) when is_map(summary_state) do
    summary_state[:finish_reason]
  end

  defp finish_reason_from_response(%Req.Response{body: body, private: private}) do
    if get_in(private, [:req_llm, :failure_classification]) do
      :error
    else
      finish_reason_from_response(body)
    end
  end

  defp finish_reason_from_response(%Response{} = response),
    do: normalize_finish_reason(response.finish_reason)

  defp finish_reason_from_response(body) when is_map(body) do
    fetch_value(body, :finish_reason)
    |> normalize_finish_reason()
  end

  defp finish_reason_from_response(_), do: nil

  defp http_status_from_response(%Req.Response{status: status}), do: status
  defp http_status_from_response(%{status: status}) when is_integer(status), do: status
  defp http_status_from_response(_), do: nil

  defp http_status_from_error(%{status: status}) when is_integer(status), do: status
  defp http_status_from_error(_), do: nil

  defp normalize_finish_reason(reason)
       when reason in [
              :stop,
              :length,
              :tool_calls,
              :content_filter,
              :error,
              :cancelled,
              :incomplete,
              :unknown
            ],
       do: reason

  defp normalize_finish_reason("stop"), do: :stop
  defp normalize_finish_reason("length"), do: :length
  defp normalize_finish_reason("tool_calls"), do: :tool_calls
  defp normalize_finish_reason("tool_use"), do: :tool_calls
  defp normalize_finish_reason("content_filter"), do: :content_filter
  defp normalize_finish_reason("cancelled"), do: :cancelled
  defp normalize_finish_reason("incomplete"), do: :incomplete
  defp normalize_finish_reason("error"), do: :error
  defp normalize_finish_reason(_), do: nil

  defp extract_reasoning_tokens(nil), do: nil

  defp extract_reasoning_tokens(%{tokens: tokens}) when is_map(tokens) do
    extract_reasoning_tokens(tokens)
  end

  defp extract_reasoning_tokens(usage) when is_map(usage) do
    usage[:reasoning] ||
      usage[:reasoning_tokens] ||
      fetch_value(usage, :completion_tokens_details, :reasoning_tokens) ||
      fetch_value(usage, :output_tokens_details, :reasoning_tokens) ||
      0
  end

  defp token_usage_measurements(%{tokens: _tokens} = usage) do
    usage
  end

  defp token_usage_measurements(usage) when is_map(usage) do
    %{
      tokens: usage,
      cost: usage[:total_cost]
    }
    |> maybe_put(:input_cost, usage[:input_cost])
    |> maybe_put(:output_cost, usage[:output_cost])
    |> maybe_put(:reasoning_cost, usage[:reasoning_cost])
    |> maybe_put(:total_cost, usage[:total_cost])
  end

  defp token_usage_measurements(_), do: %{tokens: %{}, cost: nil}

  defp maybe_put(map, _key, _value, false), do: map

  defp maybe_put(map, key, value, true) do
    Map.put(map, key, value)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp include_payloads?(context), do: context.payload_mode == :raw
end

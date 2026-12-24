defmodule Plumbline.Api.TelemetryTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Telemetry do
    @function emit_token_usage: 2
    @function exception_request: 2
    @function new_context: 2
    @function reasoning_metadata: 1
    @function stop_request: 2
    @spec emit_token_usage(LLMDB.Model.t(), map() | nil, keyword()) :: :ok
    @spec events() :: [[atom()]]
    @spec exception_request(context(), Exception.t() | term(), keyword()) :: context()
    @spec experimental_events() :: [[atom()]]
    @spec new_context(LLMDB.Model.t(), keyword(), keyword()) :: context()
    @spec observe_response(context(), any()) :: context()
    @spec observe_stream_chunk(context(), ReqLLM.StreamChunk.t()) :: context()
    @spec put_request_context(Req.Request.t(), context()) :: Req.Request.t()
    @spec put_response_context(Req.Response.t(), context()) :: Req.Response.t()
    @spec put_server_from_source(context(), any()) :: context()
    @spec reasoning_metadata(context(), map()) :: map()
    @spec request_context(Req.Request.t()) :: context() | nil
    @spec request_context_key() :: atom()
    @spec request_metadata(context(), map()) :: map()
    @spec stable_events() :: [[atom()]]
    @spec start_request(context(), any()) :: context()
    @spec stop_request(context(), any(), keyword()) :: context()
    @spec usage_from_response(any()) :: map() | nil
    @type context() :: %{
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
    @type lifecycle_mode() :: :stream | :sync
    @type payload_mode() :: :none | :raw
    @type reasoning_contract() ::
            :alibaba_thinking
            | :anthropic_thinking
            | :google_budget
            | :openai_effort
            | :openai_or_thinking
            | :platform_anthropic
            | :thinking_toggle
            | :unsupported
            | :zenmux_reasoning
    @type transport() :: :finch | :in_process | :req | :websocket
  end

  public_api ReqLLM.Telemetry.OpenTelemetry do
    @function request_exception: 1
    @function request_start: 1
    @function request_stop: 1
    @function tool_spans: 1
    @spec request_exception(map(), keyword()) :: request_terminal_stub()
    @spec request_start(map(), keyword()) :: request_start_stub()
    @spec request_stop(map(), keyword()) :: request_terminal_stub()
    @spec tool_spans(map(), keyword()) :: [tool_span_stub()]
    @type content_mode() :: :attributes | :event | :none
    @type metric_record() :: ReqLLM.OpenTelemetry.Metrics.histogram_record()
    @type otel_event() :: %{name: String.t(), attributes: map()}
    @type request_start_stub() :: %{
            name: String.t(),
            kind: :client,
            attributes: map(),
            events: [otel_event()]
          }
    @type request_terminal_stub() :: %{
            attributes: map(),
            status: span_status(),
            events: [otel_event()],
            metrics: [metric_record()],
            tool_spans: [tool_span_stub()]
          }
    @type span_status() :: :ok | {:error, String.t()}
    @type tool_span_stub() :: %{
            name: String.t(),
            kind: :internal,
            attributes: map(),
            status: span_status(),
            start_time: integer() | nil,
            end_time: integer() | nil
          }
  end

  public_api ReqLLM.Telemetry.RequestOptions do
    @spec extract(:stream | :sync, keyword()) :: map()
  end

  public_api ReqLLM.Telemetry.RequestSource do
    @callback server(t()) :: map()
    @spec server(t()) :: map()
    @type t() :: term()
  end
end

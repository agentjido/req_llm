defmodule Plumbline.Api.OpenTelemetryTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.OpenTelemetry do
    @function attach: 0
    @function attach: 1
    @function available?: 0
    @function detach: 0
    @function prune_stale_spans: 1
    @spec attach(term(), keyword()) ::
            :ok | {:error, :already_exists | :opentelemetry_unavailable}
    @spec available?(keyword()) :: boolean()
    @spec detach(term()) :: :ok
    @spec events() :: [[atom()]]
    @spec prune_stale_spans(term(), non_neg_integer()) :: non_neg_integer()
    @spec span_name(map()) :: String.t()
    @type attach_opt() ::
            {:adapter, module()}
            | {:content, boolean() | content_mode()}
            | {:handler_id, term()}
            | {:langfuse, boolean()}
            | {atom(), term()}
    @type content_mode() :: :attributes | :event | :none
  end

  public_api ReqLLM.OpenTelemetry.Adapter do
    @callback add_event(term(), String.t() | atom(), map(), keyword()) :: :ok
    @callback available?() :: boolean()
    @callback end_span(term(), keyword()) :: :ok
    @callback end_span_at(span :: term(), end_time :: integer(), config :: keyword()) :: :ok
    @callback metrics_available?() :: boolean()
    @callback record_histogram(map(), keyword()) :: :ok
    @callback set_attributes(term(), map(), keyword()) :: :ok
    @callback set_status(term(), :error | :ok, String.t() | nil, keyword()) :: :ok
    @callback start_child_span(
                parent :: term(),
                name :: String.t(),
                attributes :: map(),
                opts :: %{optional(:kind) => atom(), optional(:start_time) => integer()},
                config :: keyword()
              ) :: term()
    @callback start_span(String.t(), map(), keyword()) :: term()
    @optional_callbacks end_span_at: 3
    @optional_callbacks metrics_available?: 0
    @optional_callbacks record_histogram: 2
    @optional_callbacks start_child_span: 5
  end

  public_api ReqLLM.OpenTelemetry.Attributes do
    @spec cost_breakdown(map()) :: %{optional(String.t()) => number()} | nil
    @spec error_status(map()) :: nil | {String.t(), String.t()}
    @spec error_type(map()) :: String.t()
    @spec exception(map()) :: %{optional(String.t()) => term()}
    @spec exception_event(map()) :: %{optional(String.t()) => term()}
    @spec input_tokens(map()) :: term()
    @spec present(any()) :: any()
    @spec provider_name(map()) :: String.t() | nil
    @spec request_model(map()) :: String.t() | nil
    @spec start(map()) :: %{optional(String.t()) => term()}
    @spec streaming_ttfc_seconds(map()) :: float() | nil
    @spec terminal(map()) :: %{optional(String.t()) => term()}
  end

  public_api ReqLLM.OpenTelemetry.Content do
    @spec input_messages(map()) :: [String.t()]
    @spec output_messages(map()) :: [String.t()]
    @spec request_attributes(map()) :: %{optional(String.t()) => term()}
    @spec request_event_attributes(map()) :: %{optional(String.t()) => term()}
    @spec response_attributes(map()) :: %{optional(String.t()) => term()}
    @spec response_event_attributes(map()) :: %{optional(String.t()) => term()}
    @spec system_instructions(map()) :: [String.t()]
    @spec tool_definitions(map()) :: [String.t()]
  end

  public_api ReqLLM.OpenTelemetry.Metrics do
    @spec duration_boundaries() :: [number()]
    @spec exception(map(), integer() | nil) :: [histogram_record()]
    @spec stop(map(), integer() | nil) :: [histogram_record()]
    @spec token_boundaries() :: [number()]
    @type histogram_record() :: %{
            name: String.t(),
            value: number(),
            unit: String.t(),
            description: String.t(),
            boundaries: [number()],
            attributes: map()
          }
  end

  public_api ReqLLM.OpenTelemetry.OTelAdapter do
  end

  public_api ReqLLM.OpenTelemetry.SemConv do
    @spec operation_name(any()) :: String.t()
    @spec output_type(any()) :: String.t() | nil
    @spec provider_name(any()) :: String.t() | nil
    @spec span_name(any(), String.t() | nil) :: String.t()
  end

  public_api ReqLLM.OpenTelemetry.Shared do
    @spec content_mode(keyword()) :: content_mode()
    @spec error_message(any()) :: String.t() | nil
    @spec merge_langfuse(map(), map(), keyword()) :: map()
    @type content_mode() :: :attributes | :event | :none
  end
end

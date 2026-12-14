defmodule ReqLLM.OpenTelemetry.OTelAdapter do
  @moduledoc """
  Default `ReqLLM.OpenTelemetry.Adapter` implementation, backed by the
  Erlang OpenTelemetry SDK (`:otel_tracer`, `:otel_span`, `:otel_meter`).

  Used automatically by `ReqLLM.OpenTelemetry.attach/2`. Public so that
  custom adapters can `defdelegate` the callbacks they don't need to
  override — see `ReqLLM.OpenTelemetry.Adapter` for the wrapping pattern.
  """

  @behaviour ReqLLM.OpenTelemetry.Adapter

  @instrument_table :req_llm_open_telemetry_instruments
  @otel_schema_url "https://opentelemetry.io/schemas/1.37.0"

  @impl true
  def available? do
    Enum.all?(
      [
        {:otel_tracer_provider, :get_tracer, 4},
        {:otel_tracer, :start_span, 3},
        {:otel_span, :set_attributes, 2},
        {:otel_span, :add_event, 3},
        {:otel_span, :set_status, 2},
        {:otel_span, :set_status, 3},
        {:otel_span, :end_span, 1}
      ],
      fn {module, function, arity} ->
        Code.ensure_loaded?(module) and function_exported?(module, function, arity)
      end
    )
  end

  @impl true
  def metrics_available? do
    Enum.all?(
      [
        {:otel_meter_provider, :get_meter, 3},
        {:otel_meter, :create_histogram, 3},
        {:otel_histogram, :record, 4},
        {:otel_ctx, :get_current, 0}
      ],
      fn {module, function, arity} ->
        Code.ensure_loaded?(module) and function_exported?(module, function, arity)
      end
    )
  end

  @impl true
  def start_span(name, attributes, _config) do
    call(:otel_tracer, :start_span, [tracer(), name, %{kind: :client, attributes: attributes}])
  end

  @impl true
  def set_attributes(span, attributes, _config) do
    call(:otel_span, :set_attributes, [span, attributes])
    :ok
  end

  @impl true
  def add_event(span, name, attributes, _config) do
    call(:otel_span, :add_event, [span, name, attributes])
    :ok
  end

  @impl true
  def set_status(span, :ok, nil, _config) do
    call(:otel_span, :set_status, [span, :ok])
    :ok
  end

  def set_status(span, :ok, message, _config) do
    call(:otel_span, :set_status, [span, :ok, message])
    :ok
  end

  def set_status(span, :error, nil, _config) do
    call(:otel_span, :set_status, [span, :error])
    :ok
  end

  def set_status(span, :error, message, _config) do
    call(:otel_span, :set_status, [span, :error, message])
    :ok
  end

  @impl true
  def end_span(span, _config) do
    call(:otel_span, :end_span, [span])
    :ok
  end

  @impl true
  def start_child_span(parent, name, attributes, opts, config) do
    if child_span_available?() do
      ctx = call(:otel_ctx, :get_current, [])
      child_ctx = call(:otel_tracer, :set_current_span, [ctx, parent])

      span_opts =
        %{
          kind: Map.get(opts, :kind, :internal),
          attributes: attributes
        }
        |> maybe_put(:start_time, Map.get(opts, :start_time))

      call(:otel_tracer, :start_span, [child_ctx, tracer(), name, span_opts])
    else
      start_span(name, attributes, config)
    end
  end

  @impl true
  def end_span_at(span, end_time, config) when is_integer(end_time) do
    if Code.ensure_loaded?(:otel_span) and function_exported?(:otel_span, :end_span, 2) do
      call(:otel_span, :end_span, [span, end_time])
    else
      end_span(span, config)
    end

    :ok
  end

  defp child_span_available? do
    Enum.all?(
      [
        {:otel_ctx, :get_current, 0},
        {:otel_tracer, :set_current_span, 2},
        {:otel_tracer, :start_span, 4}
      ],
      fn {module, function, arity} ->
        Code.ensure_loaded?(module) and function_exported?(module, function, arity)
      end
    )
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @impl true
  def record_histogram(record, _config) do
    instrument = ensure_instrument(record)
    ctx = call(:otel_ctx, :get_current, [])

    call(:otel_histogram, :record, [
      ctx,
      instrument,
      record.value,
      ReqLLM.OpenTelemetry.Translator.atomize(record.attributes)
    ])

    :ok
  end

  defp ensure_instrument(%{name: name} = record) do
    ensure_instrument_table()
    instrument_name = otel_instrument_name(name)

    case :ets.lookup(@instrument_table, instrument_name) do
      [{^instrument_name, instrument}] ->
        instrument

      [] ->
        instrument =
          call(:otel_meter, :create_histogram, [
            meter(),
            instrument_name,
            instrument_config(record)
          ])

        if :ets.insert_new(@instrument_table, {instrument_name, instrument}) do
          instrument
        else
          [{^instrument_name, existing}] = :ets.lookup(@instrument_table, instrument_name)
          existing
        end
    end
  end

  defp ensure_instrument_table do
    ReqLLM.OpenTelemetry.Storage.ensure_tables()
  end

  defp instrument_config(record) do
    base = %{
      description: Map.get(record, :description, ""),
      unit: Map.get(record, :unit, "")
    }

    case Map.get(record, :boundaries, []) do
      [] ->
        base

      [_ | _] = boundaries ->
        Map.put(base, :advisory_params, %{explicit_bucket_boundaries: boundaries})
    end
  end

  defp otel_instrument_name(name) when is_atom(name), do: name
  defp otel_instrument_name(name), do: String.to_atom(name)

  defp meter do
    call(
      :otel_meter_provider,
      :get_meter,
      [
        :req_llm,
        application_version(),
        @otel_schema_url
      ]
    )
  end

  defp tracer do
    call(
      :otel_tracer_provider,
      :get_tracer,
      [
        :req_llm,
        application_version(),
        @otel_schema_url
      ]
    )
  end

  defp call(module, function, arguments) do
    apply(module, function, arguments)
  end

  defp application_version do
    case Application.spec(:req_llm, :vsn) do
      nil -> nil
      version -> to_string(version)
    end
  end
end

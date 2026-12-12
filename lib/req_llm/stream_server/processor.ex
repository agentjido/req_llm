defmodule ReqLLM.StreamServer.Processor do
  @moduledoc false

  alias ReqLLM.MapAccess
  alias ReqLLM.Provider.FinishReason
  alias ReqLLM.StreamChunk
  alias ReqLLM.Streaming.Decoder
  alias ReqLLM.Telemetry.StreamHooks

  require Logger
  require ReqLLM.Debug, as: Debug

  @spec decode(binary(), Decoder.t()) :: {[StreamChunk.t()], boolean(), Decoder.t()}
  def decode(chunk, decoder) do
    case Decoder.decode(chunk, decoder) do
      {:ok, chunks, terminated?, decoder} ->
        {chunks, terminated?, decoder}

      {:error, reason, decoder} ->
        Logger.warning("Protocol parse error: #{inspect(reason)}")
        {[], false, decoder}
    end
  end

  @spec project_chunk(StreamChunk.t(), map()) :: {StreamChunk.t() | nil, map()}
  def project_chunk(%StreamChunk{type: :meta, metadata: meta} = chunk, timing)
      when is_map(meta) do
    started = MapAccess.get(meta, :builtin_tool_started)
    timing = record_builtin_start(timing, started)
    metadata = Map.drop(meta, [:builtin_tool_started, "builtin_tool_started"])

    metadata =
      if is_map(started) do
        Map.put(metadata, :builtin_tool_started, %{
          id: MapAccess.get(started, :id),
          name: MapAccess.get(started, :name),
          index: MapAccess.get(started, :index)
        })
      else
        metadata
      end

    public_chunk = if map_size(metadata) == 0, do: nil, else: %{chunk | metadata: metadata}
    {public_chunk, timing}
  end

  def project_chunk(%StreamChunk{type: :tool_call, metadata: meta} = chunk, timing)
      when is_map(meta) do
    timing = record_builtin_done(timing, meta)
    public_chunk = %{chunk | metadata: Map.drop(meta, [:done_at_unix_nano, "done_at_unix_nano"])}
    {public_chunk, timing}
  end

  def project_chunk(chunk, timing), do: {chunk, timing}

  @spec object_json_mode?(atom(), term()) :: boolean()
  def object_json_mode?(provider, canonical_json) do
    case ReqLLM.Provider.Declarations.first_party(provider, :resolved_object_json_mode?, 1) do
      {:ok, provider_module} -> provider_module.resolved_object_json_mode?(canonical_json)
      :error -> false
    end
  end

  @spec push_object_json(iodata(), boolean(), StreamChunk.t() | nil) :: iodata()
  def push_object_json(obj_acc, true, %StreamChunk{type: :content, text: text})
      when is_binary(text),
      do: [obj_acc, text]

  def push_object_json(obj_acc, _object_json_mode?, _public_chunk), do: obj_acc

  @spec final_object_chunks(boolean(), iodata()) :: [StreamChunk.t()]
  def final_object_chunks(false, _object_acc), do: []

  def final_object_chunks(true, object_acc) do
    full = object_acc |> IO.iodata_to_binary() |> String.trim()

    Debug.dbug(fn -> "JSON mode finalize: accumulated=#{inspect(full)}" end,
      component: :stream_server
    )

    case Jason.decode(full) do
      {:ok, obj} ->
        Debug.dbug(fn -> "Parsed object: #{inspect(obj)}" end, component: :stream_server)
        [StreamChunk.tool_call("structured_output", obj)]

      {:error, reason} ->
        Debug.dbug(fn -> "Failed to parse JSON: #{inspect(reason)}" end,
          component: :stream_server
        )

        []
    end
  end

  @spec final_metadata(map(), integer() | nil, list(), map() | nil, boolean()) :: map()
  def final_metadata(metadata, http_status, headers, telemetry, terminated?) do
    default_finish =
      if terminated? or Map.get(metadata, :terminal?) == true, do: :stop, else: :incomplete

    metadata
    |> Map.put(:status, http_status)
    |> Map.put(:headers, headers)
    |> StreamHooks.put_request_id(telemetry)
    |> normalize_public_stream_finish_reason()
    |> Map.put_new(:finish_reason, default_finish)
    |> Map.delete(:terminal?)
  end

  @spec error_metadata(map(), term()) :: map()
  def error_metadata(final_metadata, reason) do
    final_metadata
    |> Map.put(:finish_reason, :error)
    |> Map.put(:error, reason)
  end

  defp record_builtin_start(timing, started) when is_map(started) do
    id = MapAccess.get(started, :id)
    t = MapAccess.get(started, :started_at_unix_nano)

    if not is_nil(id) and is_integer(t) do
      Map.update(timing, id, %{start_unix_nano: t}, &Map.put(&1, :start_unix_nano, t))
    else
      timing
    end
  end

  defp record_builtin_start(timing, _started), do: timing

  defp record_builtin_done(timing, meta) do
    id = MapAccess.get(meta, :id)
    t = MapAccess.get(meta, :done_at_unix_nano)

    if MapAccess.get(meta, :builtin?) == true and not is_nil(id) and is_integer(t) do
      Map.update(timing, id, %{end_unix_nano: t}, &Map.put(&1, :end_unix_nano, t))
    else
      timing
    end
  end

  defp normalize_public_stream_finish_reason(%{finish_reason: reason} = meta),
    do: %{meta | finish_reason: FinishReason.normalize(:public_stream, reason)}

  defp normalize_public_stream_finish_reason(meta), do: meta
end

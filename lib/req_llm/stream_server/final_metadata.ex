defmodule ReqLLM.StreamServer.FinalMetadata do
  @moduledoc false

  alias ReqLLM.Provider.FinishReason
  alias ReqLLM.Telemetry.StreamHooks

  @doc false
  @spec build(map(), integer() | nil, list(), map() | nil, boolean()) :: map()
  def build(metadata, http_status, headers, telemetry, terminated?) do
    meta =
      metadata
      |> Map.put(:status, http_status)
      |> Map.put(:headers, headers)
      |> StreamHooks.put_request_id(telemetry)
      |> normalize_public_stream_finish_reason()

    cleanly_terminated? =
      terminated? or Map.get(metadata, :terminal?) == true

    meta =
      if cleanly_terminated? do
        Map.put_new(meta, :finish_reason, :stop)
      else
        Map.put_new(meta, :finish_reason, :incomplete)
      end

    Map.delete(meta, :terminal?)
  end

  @doc false
  @spec error(map(), term()) :: map()
  def error(final_metadata, reason) do
    final_metadata
    |> Map.put(:finish_reason, :error)
    |> Map.put(:error, reason)
  end

  defp normalize_public_stream_finish_reason(%{finish_reason: reason} = meta),
    do: %{meta | finish_reason: FinishReason.normalize(:public_stream, reason)}

  defp normalize_public_stream_finish_reason(meta), do: meta
end

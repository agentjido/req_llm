defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.GeneratedImages do
  @moduledoc false

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response.MediaCapture

  @spec init(map() | nil, keyword() | map()) :: map() | nil
  def init(state, opts) do
    case MediaCapture.new(opts) do
      nil -> state
      capture -> Map.put(state || %{}, :media_capture, capture)
    end
  end

  @spec buffered(map(), list(), keyword() | map()) :: map()
  def buffered(meta, output, opts) do
    case MediaCapture.new(opts) do
      nil -> meta
      capture -> MediaCapture.put(meta, collect(output, capture))
    end
  end

  @spec stream([ReqLLM.StreamChunk.t()], map(), term(), term()) ::
          {[ReqLLM.StreamChunk.t()], map()}
  def stream(chunks, %{media_capture: capture} = state, type, data) do
    updated = process_event(type, data, capture)
    {MediaCapture.emit(chunks, capture, updated), %{state | media_capture: updated}}
  end

  def stream(chunks, state, _, _), do: {chunks, state}

  defp process_event("response.output_item.done", %{"item" => item} = data, capture),
    do: add(item, data["output_index"], capture)

  defp process_event("response.completed", %{"response" => response}, capture),
    do: collect(ReqLLM.MapAccess.get(response, :output), capture)

  defp process_event("response.completed", data, capture), do: collect(data["output"], capture)
  defp process_event(_, _, capture), do: capture

  defp collect(items, capture) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.reduce(capture, fn {item, index}, acc -> add(item, index, acc) end)
  end

  defp collect(_, capture), do: capture

  defp add(
         %{"type" => "image_generation_call", "status" => "completed", "result" => encoded} = item,
         index,
         capture
       )
       when is_binary(encoded) do
    id = item["id"]
    keys = identities(id, index)

    with [_ | _] <- keys,
         false <- Enum.any?(keys, &MapSet.member?(capture.seen, &1)),
         {:ok, bytes} when bytes != "" <-
           Base.decode64(encoded, padding: false, ignore: :whitespace) do
      part = ContentPart.image(bytes, declared_type(item["output_format"]))
      info = %{"protocol" => "openai_responses", "source" => "tool_output", "item_id" => id}
      capture = MediaCapture.add(capture, part, info)
      %{capture | seen: Enum.reduce(keys, capture.seen, &MapSet.put(&2, &1))}
    else
      _ -> capture
    end
  end

  defp add(_, _, capture), do: capture

  defp identities(id, index) do
    ids = if is_binary(id) and id != "", do: [{:id, id}], else: []
    if is_integer(index) and index >= 0, do: [{:index, index} | ids], else: ids
  end

  defp declared_type(format) when format in ["png", "webp", "jpeg"], do: "image/" <> format
  defp declared_type(_), do: "application/octet-stream"
end

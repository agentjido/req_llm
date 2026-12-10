defmodule ReqLLM.StreamServer.ObjectJSON do
  @moduledoc false

  require ReqLLM.Debug, as: Debug

  @doc false
  @spec mode?(atom(), term()) :: boolean()
  def mode?(provider, canonical_json) do
    case ReqLLM.Provider.Declarations.first_party(provider, :resolved_object_json_mode?, 1) do
      {:ok, provider_module} -> provider_module.resolved_object_json_mode?(canonical_json)
      :error -> false
    end
  end

  @doc false
  @spec push(iodata(), boolean(), ReqLLM.StreamChunk.t() | nil, ReqLLM.StreamChunk.t()) ::
          iodata()
  def push(obj_acc, object_json_mode?, public_chunk, chunk) do
    if object_json_mode? and content_chunk?(public_chunk) do
      [obj_acc, chunk.text]
    else
      obj_acc
    end
  end

  @doc false
  @spec final_chunks(boolean(), iodata()) :: [ReqLLM.StreamChunk.t()]
  def final_chunks(object_json_mode?, object_acc) do
    if object_json_mode? do
      full = object_acc |> IO.iodata_to_binary() |> String.trim()

      Debug.dbug(fn -> "JSON mode finalize: accumulated=#{inspect(full)}" end,
        component: :stream_server
      )

      case Jason.decode(full) do
        {:ok, obj} ->
          Debug.dbug(fn -> "Parsed object: #{inspect(obj)}" end, component: :stream_server)

          [ReqLLM.StreamChunk.tool_call("structured_output", obj)]

        {:error, reason} ->
          Debug.dbug(fn -> "Failed to parse JSON: #{inspect(reason)}" end,
            component: :stream_server
          )

          []
      end
    else
      []
    end
  end

  defp content_chunk?(%ReqLLM.StreamChunk{type: :content, text: text}) when is_binary(text),
    do: true

  defp content_chunk?(_chunk), do: false
end

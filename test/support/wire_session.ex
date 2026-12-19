defmodule ReqLLM.Test.WireSession do
  @moduledoc """
  Ordered messages for bidirectional transports and provider-owned streams.
  Capture application bytes before signing or after removing transport framing.
  """

  alias ReqLLM.Test.Wire

  @opcodes %{
    "websocket" => ~w(text binary),
    "http2_duplex" => ~w(binary),
    "in_process" => ~w(chunk)
  }

  def encode(model, transport, messages) do
    frames =
      Enum.map(messages, fn {direction, opcode, bytes} ->
        if transport == "http2_duplex" and :binary.match(bytes, ":chunk-signature") != :nomatch,
          do: raise("Refusing signed HTTP/2 frame")

        Map.merge(Wire.payload(bytes), %{"direction" => direction, "opcode" => opcode})
      end)

    doc = %{
      "format" => "reqllm-wire-2",
      "model_spec" => model,
      "transport" => transport,
      "frames" => frames,
      "sequence" => sequence(frames)
    }

    decode!(doc, model, transport)
    doc
  end

  def decode!(
        %{
          "format" => "reqllm-wire-2",
          "model_spec" => model,
          "transport" => transport,
          "frames" => [_ | _] = frames,
          "sequence" => sha
        },
        model,
        transport
      ) do
    opcodes = Map.fetch!(@opcodes, transport)
    if sha != sequence(frames), do: raise("Changed message sequence")

    Enum.map(frames, fn %{"direction" => direction, "opcode" => opcode} = frame ->
      unless direction in ["client", "server"] and opcode in opcodes,
        do: raise("Invalid message type")

      {direction, opcode, Wire.bytes!(frame)}
    end)
  end

  defp sequence(frames) do
    frames
    |> Enum.map(&[&1["direction"], &1["opcode"], &1["sha256"]])
    |> Jason.encode!()
    |> Wire.digest()
  end

  def chunks(model, chunks) do
    chunks = Enum.to_list(chunks)

    messages =
      Enum.map(chunks, fn %ReqLLM.StreamChunk{} = chunk ->
        {"server", "chunk", Jason.encode!(Map.from_struct(chunk))}
      end)

    doc = encode(model, "in_process", messages)
    if replay_chunks(doc, model) !== chunks, do: raise("Unsupported stream chunk fields")
    doc
  end

  def replay_chunks(doc, model) do
    doc
    |> decode!(model, "in_process")
    |> Enum.map(fn {"server", "chunk", bytes} ->
      data = Jason.decode!(bytes)

      fields =
        for key <- Map.keys(Map.from_struct(%ReqLLM.StreamChunk{type: :meta})), into: %{} do
          {key, Map.fetch!(data, Atom.to_string(key))}
        end

      type =
        Enum.find(
          [:content, :content_part, :thinking, :tool_call, :meta],
          &(Atom.to_string(&1) == fields.type)
        )

      if is_nil(type), do: raise("Unknown chunk type")
      struct!(ReqLLM.StreamChunk, %{fields | type: type, metadata: metadata(fields.metadata)})
    end)
  end

  defp metadata(map) do
    for {key, val} <- map, into: %{} do
      case {key, val} do
        {"terminal?", v} ->
          {:terminal?, v}

        {"finish_reason", v} ->
          {:finish_reason,
           Enum.find([:stop, :length, :tool_calls, :error], v, &(to_string(&1) == v))}

        {"usage", v} when is_map(v) ->
          {:usage,
           Map.new(v, fn {k, n} ->
             {Enum.find([:input_tokens, :output_tokens, :total_tokens], k, &(to_string(&1) == k)),
              n}
           end)}

        other ->
          other
      end
    end
  end
end

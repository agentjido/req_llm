defmodule ReqLLM.Test.GeneratedMediaHelpers do
  @moduledoc false
  alias ReqLLM.{Context, Response, StreamResponse, StreamServer}
  alias ReqLLM.Streaming.Decoder

  def decode(provider, model, body, options \\ %{}) do
    request = %Req.Request{
      method: :post,
      options: Map.merge(%{operation: :chat, model: model.id, context: Context.new([])}, options),
      private: %{req_llm_model: model}
    }

    {_, %Req.Response{body: %Response{} = response}} =
      provider.decode_response({request, %Req.Response{status: 200, body: body}})

    response
  end

  def sse(events), do: Enum.map_join(events, &"data: #{Jason.encode!(&1)}\n\n")

  def stream(provider, model, events, opts \\ []) do
    parser = ReqLLM.Provider.Adapter.stream_protocol_parser(provider, model, opts)

    decoder =
      Decoder.new(
        provider_mod: provider,
        model: model,
        provider_opts: opts,
        protocol_parser: parser
      )

    {:ok, chunks, _, decoder} = Decoder.decode(sse(events), decoder)
    {last, _, decoder} = Decoder.flush_protocol(decoder)
    {tail, _} = Decoder.flush_provider(decoder)

    server = %StreamServer{
      model: model,
      provider_mod: provider,
      http_status: 200,
      message_acc: ReqLLM.Provider.ChunkAccumulator.new()
    }

    server = StreamServer.Chunks.enqueue_chunks(chunks ++ last ++ tail, server)
    metadata = StreamServer.Metadata.extract_final_metadata(server)
    {:ok, handle} = StreamResponse.MetadataHandle.start_link(fn -> metadata end)

    %StreamResponse{
      stream: :queue.to_list(server.queue),
      model: model,
      metadata_handle: handle,
      cancel: fn -> :ok end,
      context: Context.new([])
    }
  end

  def assert_parity(response, make_stream) do
    import ExUnit.Assertions
    expected = Response.generated_media(response)

    for consume <- [&StreamResponse.to_response/1, &StreamResponse.process_stream(&1, [])] do
      assert {:ok, streamed} = consume.(make_stream.())
      assert Response.generated_media(streamed) == expected
    end
  end
end

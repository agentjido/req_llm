defmodule ReqLLM.Test.Billing.UsageFixture do
  @moduledoc false

  import ReqLLM.Test.StreamServerHelpers, only: [start_server: 1, mock_http_task: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.StreamServer

  defmodule InProcess do
    @moduledoc false

    def stream_transport(_, _), do: :in_process

    def attach_in_process_stream(_, _, opts) do
      chunks = [
        ReqLLM.StreamChunk.text("done"),
        ReqLLM.StreamChunk.meta(%{usage: opts[:test_usage], finish_reason: :stop})
      ]

      {:ok, %ReqLLM.Provider.InProcessStream{stream: chunks}}
    end
  end

  def buffered(model, usage, id, url) do
    body = %ReqLLM.Response{
      id: id,
      model: model.id,
      context: ReqLLM.Context.new([]),
      usage: usage
    }

    request =
      Request.new(
        method: :post,
        url: url,
        options: %{adapter: fn _req -> {:ok, HTTPResponse.new(status: 200, body: body)} end},
        private: %{req_llm_model: model}
      )

    ReqLLM.Runtime.execute_prepared(request, :infinity, &{:ok, &1})
  end

  def streamed(model, usage) do
    with {:ok, stream} <-
           ReqLLM.Streaming.start_stream(InProcess, model, ReqLLM.Context.new([]),
             test_usage: usage
           ) do
      ExUnit.Callbacks.on_exit(fn -> ReqLLM.StreamResponse.close(stream) end)
      ReqLLM.StreamResponse.to_response(stream)
    end
  end

  def replay(provider, model, url, chunks) do
    server =
      start_server(
        provider_mod: provider,
        model: model,
        pricing_context: %{api: "chat", inference_geo: "global"}
      )

    try do
      mock_http_task(server)
      :ok = StreamServer.set_fixture_context(server, HTTPContext.new(url, :post, []), %{})
      Enum.each(chunks, &StreamServer.http_event(server, {:data, &1}))
      StreamServer.http_event(server, :done)
      StreamServer.await_metadata(server, 1000)
    after
      StreamServer.cancel(server)
    end
  end
end

defmodule ReqLLM.Streaming.WebSocketClientTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Streaming.Fixtures.HTTPContext
  alias ReqLLM.Streaming.WebSocketClient
  alias ReqLLM.Test.EventStreamServer

  setup do
    ReqLLM.Test.Env.isolate!(["REQ_LLM_FIXTURES_MODE"])
    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
  end

  defmodule RejectedUpgrade do
    @behaviour Plug

    @impl true
    def init(owner), do: owner

    @impl true
    def call(conn, owner) do
      send(owner, {:upgrade, conn.method, conn.request_path, Map.new(conn.req_headers)})
      Plug.Conn.send_resp(conn, 403, "fixture refused the upgrade")
    end
  end

  defmodule ErrorProvider do
    def attach_websocket_stream(_model, _context, _opts), do: {:error, :boom}
  end

  defmodule MissingWebSocketProvider do
  end

  defmodule RaisingProvider do
    def attach_websocket_stream(_model, _context, _opts), do: raise("boom")
  end

  defmodule SuccessfulProvider do
    def attach_websocket_stream(_model, _context, opts) do
      {:ok,
       %{
         url: Keyword.fetch!(opts, :stream_url),
         headers: [{"authorization", "Bearer secret"}],
         initial_messages: [Jason.encode!(%{"type" => "response.create"})],
         canonical_json: %{"type" => "response.create"}
       }}
    end
  end

  test "returns a request error when provider does not implement websocket streaming" do
    {:ok, stream_server} = EventStreamServer.start_link()
    {:ok, context} = Context.normalize("Hello")

    assert {:error, %ReqLLM.Error.API.Request{}} =
             WebSocketClient.start_stream(
               MissingWebSocketProvider,
               %LLMDB.Model{provider: :test, id: "test"},
               context,
               [],
               stream_server
             )
  end

  test "wraps provider websocket build errors" do
    {:ok, stream_server} = EventStreamServer.start_link()
    {:ok, context} = Context.normalize("Hello")

    assert {:error, {:provider_build_failed, :boom}} =
             WebSocketClient.start_stream(
               ErrorProvider,
               %LLMDB.Model{provider: :test, id: "test"},
               context,
               [],
               stream_server
             )
  end

  test "wraps provider websocket exceptions" do
    {:ok, stream_server} = EventStreamServer.start_link()
    {:ok, context} = Context.normalize("Hello")

    assert {:error, {:build_request_failed, %RuntimeError{message: "boom"}}} =
             WebSocketClient.start_stream(
               RaisingProvider,
               %LLMDB.Model{provider: :test, id: "test"},
               context,
               [],
               stream_server
             )
  end

  test "replays websocket fixtures through the stream server" do
    {:ok, stream_server} = EventStreamServer.start_link()
    {:ok, model} = ReqLLM.model("openrouter:google/gemini-3-flash-preview")
    {:ok, context} = Context.normalize("Hello")

    assert {:ok, task_pid, http_context, canonical_json} =
             WebSocketClient.start_stream(
               ReqLLM.Providers.OpenRouter,
               model,
               context,
               [fixture: "streaming"],
               stream_server
             )

    assert is_pid(task_pid)
    assert %HTTPContext{} = http_context
    assert http_context.url =~ "openrouter.ai"
    assert http_context.status == 200
    assert canonical_json["model"] == "google/gemini-3-flash-preview"

    assert_receive {task_ref, :ok}, 5_000
    assert_receive {:DOWN, ^task_ref, :process, ^task_pid, :normal}, 5_000

    assert Enum.any?(EventStreamServer.events(stream_server), &match?({:status, 200}, &1))
  end

  test "starts websocket streaming tasks with provider-built config" do
    server =
      start_supervised!(
        {Bandit, plug: {RejectedUpgrade, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "ws://127.0.0.1:#{port}/socket"
    {:ok, stream_server} = EventStreamServer.start_link()
    {:ok, context} = Context.normalize("Hello")

    assert {:ok, task_pid, http_context, canonical_json} =
             WebSocketClient.start_stream(
               SuccessfulProvider,
               %LLMDB.Model{provider: :test, id: "test"},
               context,
               [stream_url: url, connect_timeout: 1_000, receive_timeout: 1_000],
               stream_server
             )

    assert is_pid(task_pid)
    assert %HTTPContext{} = http_context
    assert http_context.url == url
    assert canonical_json == %{"type" => "response.create"}
    assert_receive {:upgrade, "GET", "/socket", headers}, 2_000
    assert headers["authorization"] == "Bearer secret"
    assert String.downcase(headers["upgrade"]) == "websocket"

    assert {:error, %WebSockex.RequestError{code: 403} = reason} =
             EventStreamServer.await(task_pid)

    refute_received {:upgrade, _, _, _}
    assert EventStreamServer.events(stream_server) == [{:error, reason}]
  end
end

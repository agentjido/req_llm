defmodule ReqLLM.Streaming.WebSocketRelayTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.Streaming.WebSocketClient
  alias ReqLLM.Streaming.WebSocketSession

  defmodule EventStreamServer do
    use GenServer

    def start_link, do: GenServer.start_link(__MODULE__, [])
    def events(pid), do: GenServer.call(pid, :events)

    @impl true
    def init(_), do: {:ok, []}

    @impl true
    def handle_call(:events, _from, state), do: {:reply, Enum.reverse(state), state}
    def handle_call({:http_event, event}, _from, state), do: {:reply, :ok, [event | state]}
  end

  defmodule ScriptedProvider do
    def attach_websocket_stream(_model, _context, opts) do
      {:ok,
       %{
         url: Keyword.fetch!(opts, :ws_url),
         headers: [],
         initial_messages: [
           Jason.encode!(%{"type" => "response.create", "script" => opts[:script]})
         ],
         canonical_json: %{"type" => "response.create"}
       }}
    end
  end

  defmodule Endpoint do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts), do: WebSockAdapter.upgrade(conn, __MODULE__.Socket, opts, [])

    defmodule Socket do
      @behaviour WebSock

      @delta ~s({"type":"response.output_text.delta","delta":"Hi"})
      @completed ~s({"type":"response.completed","response":{"id":"resp_1"}})

      @impl true
      def init(state), do: {:ok, state}

      @impl true
      def handle_in({message, _opts}, state) do
        script = Jason.decode!(message)["script"]
        respond(script, state)
      end

      defp respond("complete", state), do: {:push, [{:text, @delta}, {:text, @completed}], state}
      defp respond("error", state), do: {:push, {:text, ~s({"type":"error","code":"bad"})}, state}
      defp respond("invalid", state), do: {:push, {:text, "not json"}, state}
      defp respond("close", state), do: {:stop, :normal, state}
      defp respond("fail", state), do: {:stop, :normal, {1011, "server error"}, state}
      defp respond("too_big", state), do: {:stop, :normal, {1009, "message too big"}, state}

      @impl true
      def handle_info(_message, state), do: {:ok, state}
    end
  end

  setup do
    fixtures_mode = System.get_env("REQ_LLM_FIXTURES_MODE")
    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")

    on_exit(fn ->
      if fixtures_mode,
        do: System.put_env("REQ_LLM_FIXTURES_MODE", fixtures_mode),
        else: System.delete_env("REQ_LLM_FIXTURES_MODE")
    end)

    server =
      start_supervised!(
        {Bandit,
         plug: Endpoint,
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    {:ok, ws_url: "ws://127.0.0.1:#{port}/socket"}
  end

  defp relay(opts) do
    {:ok, stream_server} = EventStreamServer.start_link()
    {:ok, context} = Context.normalize("Hello")

    assert {:ok, task_pid, _http_context, %{"type" => "response.create"}} =
             WebSocketClient.start_stream(
               ScriptedProvider,
               %LLMDB.Model{provider: :test, id: "test"},
               context,
               Keyword.merge([connect_timeout: 2_000, receive_timeout: 2_000], opts),
               stream_server
             )

    task_ref = Process.monitor(task_pid)
    assert_receive {:DOWN, ^task_ref, :process, ^task_pid, _reason}, 5_000
    EventStreamServer.events(stream_server)
  end

  defp handshake, do: [{:status, 101}, {:headers, [{"upgrade", "websocket"}]}]

  test "relays text frames in order until the terminal event", %{ws_url: ws_url} do
    events = relay(ws_url: ws_url, script: "complete")

    assert events ==
             handshake() ++
               [
                 {:data, ~s({"type":"response.output_text.delta","delta":"Hi"})},
                 {:data, ~s({"type":"response.completed","response":{"id":"resp_1"}})}
               ]
  end

  test "turns a provider error event into one stream error", %{ws_url: ws_url} do
    events = relay(ws_url: ws_url, script: "error")

    assert events ==
             handshake() ++
               [{:error, {:websocket_error_event, %{"type" => "error", "code" => "bad"}}}]
  end

  test "reports frames that are not JSON as invalid messages", %{ws_url: ws_url} do
    assert [_status, _headers, {:error, {:invalid_websocket_message, %Jason.DecodeError{}}}] =
             relay(ws_url: ws_url, script: "invalid")
  end

  test "ends without an error when the server closes normally", %{ws_url: ws_url} do
    assert relay(ws_url: ws_url, script: "close") == handshake()
  end

  test "reports an abnormal close code as the stream error", %{ws_url: ws_url} do
    assert relay(ws_url: ws_url, script: "fail") ==
             handshake() ++ [{:error, {:remote, 1011, "server error"}}]
  end

  test "reports an oversized message as an error when no fallback transport is configured", %{
    ws_url: ws_url
  } do
    assert relay(ws_url: ws_url, script: "too_big") ==
             handshake() ++ [{:error, {:remote, 1009, "message too big"}}]
  end

  test "reports a connection failure without a handshake" do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    assert [{:error, %WebSockex.ConnError{}}] =
             relay(ws_url: "ws://127.0.0.1:#{port}/socket", script: "complete")
  end

  test "streams over a caller-owned session and leaves it open", %{ws_url: ws_url} do
    {:ok, session} = WebSocketSession.start_link(ws_url)
    on_exit(fn -> if Process.alive?(session), do: WebSocketSession.close(session) end)

    events =
      relay(
        ws_url: "ws://unused.invalid/socket",
        script: "complete",
        provider_options: [openai_websocket_session: session]
      )

    assert List.last(events) ==
             {:data, ~s({"type":"response.completed","response":{"id":"resp_1"}})}

    assert Process.alive?(session)
    assert :ok = WebSocketSession.await_connected(session, 0)
  end
end

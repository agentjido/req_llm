defmodule ReqLLM.StreamTransportRecordTest do
  @moduledoc """
  Characterizes which transport each decision point records for a stream and
  which transport carries the request on a local Bandit endpoint.

  The assertions record today's behavior, including the places where the
  recorded transport differs from the transport that carried the request.
  """
  use ExUnit.Case, async: false

  alias ReqLLM.{Context, RequestPlan, StreamChunk, Streaming, StreamResponse}
  alias ReqLLM.Provider.InProcessStream
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Streaming.WebSocketSession

  @moduletag :capture_log

  defmodule Router do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/v1/responses" do
      cfg = conn.private.cfg
      WebSockAdapter.upgrade(conn, cfg.socket, cfg.owner, [])
    end

    post "/v1/responses" do
      cfg = conn.private.cfg
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(cfg.owner, {:wire, :sse_post, Jason.decode!(body)})

      events = [
        %{"type" => "response.output_text.delta", "delta" => "over sse"},
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_sse",
            "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
          }
        }
      ]

      payload = Enum.map_join(events, "", &("data: " <> Jason.encode!(&1) <> "\n\n"))

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, payload)
    end
  end

  defmodule Endpoint do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      conn
      |> Plug.Conn.put_private(:cfg, Map.new(opts))
      |> Router.call(Router.init([]))
    end
  end

  defmodule EchoSocket do
    @behaviour WebSock

    @impl true
    def init(owner), do: {:ok, owner}

    @impl true
    def handle_in({message, _opts}, owner) do
      send(owner, {:wire, :websocket_frame, Jason.decode!(message)})

      messages = [
        {:text, Jason.encode!(%{"type" => "response.output_text.delta", "delta" => "over ws"})},
        {:text,
         Jason.encode!(%{
           "type" => "response.completed",
           "response" => %{
             "id" => "resp_ws",
             "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
           }
         })}
      ]

      {:push, messages, owner}
    end

    @impl true
    def handle_info(_message, owner), do: {:ok, owner}
  end

  defmodule TooBigSocket do
    @behaviour WebSock

    @impl true
    def init(owner), do: {:ok, owner}

    @impl true
    def handle_in({message, _opts}, owner) do
      send(owner, {:wire, :websocket_frame, Jason.decode!(message)})
      {:stop, :normal, {1009, "message too big"}, owner}
    end

    @impl true
    def handle_info(_message, owner), do: {:ok, owner}
  end

  defmodule FinchProbe do
    @behaviour ReqLLM.FinchRequestAdapter

    @impl true
    def call(request) do
      plan = request.private[:req_llm_request_plan] || %{}
      method = request.method |> to_string() |> String.downcase() |> String.to_atom()

      send(
        Application.fetch_env!(:req_llm, :stream_transport_record_owner),
        {:finch_request, method, request.path, plan}
      )

      request
    end
  end

  defmodule CountingSession do
    use GenServer

    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner), do: {:ok, owner}

    @impl true
    def handle_call(:http_fallback?, _from, owner) do
      send(owner, :fallback_checked)
      {:reply, true, owner}
    end
  end

  defmodule InProcessProvider do
    def stream_transport(_model, _opts), do: :in_process

    def attach_in_process_stream(_model, _context, opts) do
      send(opts[:owner], {:wire, :in_process_attach})

      {:ok,
       InProcessStream.new([
         StreamChunk.text("in process"),
         StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
       ])}
    end
  end

  setup context do
    Application.put_env(:req_llm, :stream_transport_record_owner, self())
    previous_adapter = Application.fetch_env(:req_llm, :finch_request_adapter)
    Application.put_env(:req_llm, :finch_request_adapter, FinchProbe)

    on_exit(fn ->
      Application.delete_env(:req_llm, :stream_transport_record_owner)

      case previous_adapter do
        {:ok, adapter} -> Application.put_env(:req_llm, :finch_request_adapter, adapter)
        :error -> Application.delete_env(:req_llm, :finch_request_adapter)
      end
    end)

    socket = Map.get(context, :socket, EchoSocket)

    server =
      start_supervised!(
        {Bandit, plug: {Endpoint, owner: self(), socket: socket}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)

    handler = "stream-transport-record-#{System.unique_integer([:positive])}"
    owner = self()

    :ok =
      :telemetry.attach_many(
        handler,
        [[:req_llm, :request, :start], [:req_llm, :request, :stop]],
        fn [_, _, phase], _measurements, metadata, _config ->
          send(owner, {:telemetry, phase, metadata.transport, metadata.mode})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, base_url: "http://127.0.0.1:#{port}/v1", port: port}
  end

  describe "OpenAI Responses over Finch" do
    test "default transport is recorded as Finch everywhere and the request goes over Finch", %{
      base_url: base_url
    } do
      opts = stream_opts(base_url)

      assert %{plan: :finch, build: :finch} = decisions(opts)

      assert {:ok, response} = ReqLLM.stream_text("openai:gpt-5", "hello", opts)
      assert StreamResponse.text(response) == "over sse"

      assert_receive {:wire, :sse_post, %{"model" => "gpt-5"}}
      refute_received {:wire, :websocket_frame, _frame}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :finch}}
      assert_telemetry(:finch)
    end

    test "explicit SSE is recorded as Finch everywhere and the request goes over Finch", %{
      base_url: base_url
    } do
      opts = stream_opts(base_url, openai_stream_transport: :sse)

      assert %{plan: :finch, build: :finch} = decisions(opts)

      assert {:ok, response} = ReqLLM.stream_text("openai:gpt-5", "hello", opts)
      assert StreamResponse.text(response) == "over sse"

      assert_receive {:wire, :sse_post, _body}
      refute_received {:wire, :websocket_frame, _frame}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :finch}}
      assert_telemetry(:finch)
    end
  end

  describe "OpenAI Responses over WebSocket" do
    test "WebSocket is recorded as WebSocket everywhere and no Finch request is made", %{
      base_url: base_url
    } do
      opts = stream_opts(base_url, openai_stream_transport: :websocket)

      assert %{plan: :websocket, build: :websocket} = decisions(opts)

      assert {:ok, response} = ReqLLM.stream_text("openai:gpt-5", "hello", opts)
      assert StreamResponse.text(response) == "over ws"

      assert_receive {:wire, :websocket_frame, %{"type" => "response.create"}}
      refute_received {:wire, :sse_post, _body}
      refute_received {:finch_request, _method, _path, _plan}
      assert_telemetry(:websocket)
    end

    test "a healthy caller-owned session is recorded as WebSocket and carries the request", %{
      base_url: base_url
    } do
      session = start_session(base_url)

      opts =
        stream_opts(base_url,
          openai_stream_transport: :websocket,
          openai_websocket_session: session
        )

      assert %{plan: :websocket, build: :websocket} = decisions(opts)
      refute WebSocketSession.http_fallback?(session)

      assert {:ok, response} = ReqLLM.stream_text("openai:gpt-5", "hello", opts)
      assert StreamResponse.text(response) == "over ws"

      assert_receive {:wire, :websocket_frame, %{"type" => "response.create"}}
      refute_received {:wire, :sse_post, _body}
      refute_received {:finch_request, _method, _path, _plan}
      assert_telemetry(:websocket)
      WebSocketSession.close(session)
    end
  end

  describe "OpenAI Responses WebSocket with HTTP fallback" do
    @describetag socket: TooBigSocket

    test "the first turn that falls back is recorded as WebSocket while Finch carries the retry",
         %{base_url: base_url} do
      opts = stream_opts(base_url, openai_stream_transport: :websocket)

      assert %{plan: :websocket, build: :websocket} = decisions(opts)

      assert {:ok, response} = ReqLLM.stream_text("openai:gpt-5", "hello", opts)
      assert StreamResponse.text(response) == "over sse"

      assert_receive {:wire, :websocket_frame, %{"type" => "response.create"}}
      assert_receive {:wire, :sse_post, _body}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :finch}}
      assert_telemetry(:websocket)
    end

    test "after a sticky fallback the plan says Finch but the diagnostic and request metadata still say WebSocket",
         %{base_url: base_url} do
      session = start_session(base_url)

      opts =
        stream_opts(base_url,
          openai_stream_transport: :websocket,
          openai_websocket_session: session
        )

      assert %{plan: :websocket, build: :websocket} = decisions(opts)

      assert {:ok, first} = ReqLLM.stream_text("openai:gpt-5", "first", opts)
      assert StreamResponse.text(first) == "over sse"
      assert_receive {:wire, :websocket_frame, %{"type" => "response.create"}}
      assert_receive {:wire, :sse_post, _body}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :finch}}
      assert_telemetry(:websocket)
      assert WebSocketSession.http_fallback?(session)

      assert %{plan: :finch, build: :websocket} = decisions(opts)

      assert {:ok, second} = ReqLLM.stream_text("openai:gpt-5", "second", opts)
      assert StreamResponse.text(second) == "over sse"

      refute_received {:wire, :websocket_frame, _frame}
      assert_receive {:wire, :sse_post, _body}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :websocket}}
      assert_telemetry(:finch)
      WebSocketSession.close(session)
    end

    test "stream_object records the same sticky-fallback split as stream_text", %{
      base_url: base_url
    } do
      session = start_session(base_url)

      opts =
        stream_opts(base_url,
          openai_stream_transport: :websocket,
          openai_websocket_session: session
        )

      schema = [answer: [type: :string, required: true]]

      assert %{plan: :websocket, build: :websocket} = decisions(opts, :object)

      assert {:ok, first} = ReqLLM.stream_object("openai:gpt-5", "first", schema, opts)
      assert StreamResponse.text(first) == "over sse"
      assert_receive {:wire, :websocket_frame, %{"type" => "response.create"}}
      assert_receive {:wire, :sse_post, _body}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :finch}}
      assert_telemetry(:websocket)
      assert WebSocketSession.http_fallback?(session)

      assert %{plan: :finch, build: :websocket} = decisions(opts, :object)

      assert {:ok, %{transport: :websocket}} =
               ReqLLM.plan("openai:gpt-5", :object, Keyword.put(opts, :stream, true))

      assert {:ok, second} = ReqLLM.stream_object("openai:gpt-5", "second", schema, opts)
      assert StreamResponse.text(second) == "over sse"

      refute_received {:wire, :websocket_frame, _frame}
      assert_receive {:wire, :sse_post, _body}
      assert_receive {:finch_request, :post, "/v1/responses", %{transport: :websocket}}
      assert_telemetry(:finch)
      WebSocketSession.close(session)
    end

    test "stream_object asks the session about its fallback once and reuses the answer", %{
      base_url: base_url
    } do
      {:ok, session} = CountingSession.start_link(self())

      opts =
        stream_opts(base_url,
          openai_stream_transport: :websocket,
          openai_websocket_session: session
        )

      schema = [answer: [type: :string, required: true]]

      assert {:ok, response} = ReqLLM.stream_object("openai:gpt-5", "hello", schema, opts)
      assert StreamResponse.text(response) == "over sse"

      assert_receive :fallback_checked
      refute_received :fallback_checked
      assert_receive {:wire, :sse_post, _body}
      assert_telemetry(:finch)
    end
  end

  describe "per-request Finch callback on object streams" do
    test "OpenAI stream_object rejects on_finch_request today while stream_text accepts it", %{
      base_url: base_url
    } do
      schema = [answer: [type: :string, required: true]]
      opts = stream_opts(base_url, openai_stream_transport: :sse)
      probe = fn request -> request end

      assert_raise ArgumentError, ~r/unknown option :on_finch_request/, fn ->
        ReqLLM.stream_object("openai:gpt-5", "hello", schema, [on_finch_request: probe] ++ opts)
      end

      assert {:ok, response} =
               ReqLLM.stream_text("openai:gpt-5", "hello", [on_finch_request: probe] ++ opts)

      assert StreamResponse.text(response) == "over sse"
    end
  end

  describe "in-process streams" do
    test "an in-process provider is recorded as in-process and uses neither Finch nor a socket" do
      model = %LLMDB.Model{provider: :test, id: "probe"}

      assert {:ok, %RequestPlan{transport: :in_process}} =
               RequestPlan.from_stream(model, :chat, InProcessProvider, owner: self())

      assert {:ok, response} =
               Streaming.start_stream(InProcessProvider, model, Context.new([Context.user("hi")]),
                 owner: self()
               )

      assert StreamResponse.text(response) == "in process"

      assert_receive {:wire, :in_process_attach}
      refute_received {:finch_request, _method, _path, _plan}
      assert_telemetry(:in_process)
    end
  end

  defp stream_opts(base_url, provider_options \\ []) do
    [
      base_url: base_url,
      api_key: "test-key-12345",
      receive_timeout: 5_000,
      max_retries: 0,
      provider_options: provider_options
    ]
  end

  defp decisions(opts, operation \\ :chat) do
    {:ok, model} = ReqLLM.model("openai:gpt-5")
    {:ok, plan} = RequestPlan.from_stream(model, operation, OpenAI, opts)
    {:ok, built} = RequestPlan.build(model, operation, Keyword.put(opts, :stream, true))
    %{plan: plan.transport, build: built.transport}
  end

  defp start_session(base_url) do
    {:ok, model} = ReqLLM.model("openai:gpt-5")

    {:ok, session} =
      OpenAI.start_responses_session(model, base_url: base_url, api_key: "test-key-12345")

    session
  end

  defp assert_telemetry(transport) do
    assert_receive {:telemetry, :start, ^transport, :stream}
    assert_receive {:telemetry, :stop, ^transport, :stream}
    refute_received {:telemetry, _phase, _other_transport, _mode}
  end
end

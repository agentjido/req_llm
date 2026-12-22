defmodule ReqLLM.Bedrock.BidiStreamSessionTest do
  @moduledoc """
  Tests how the Bedrock bidirectional client signs outbound events, delegates
  to its HTTP/2 transport session, and closes, using a fake transport.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Bedrock.BidiStream
  alias ReqLLM.Bedrock.NovaSonic
  alias ReqLLM.Providers.AmazonBedrock.AWSEventStream

  @seed_signature String.duplicate("a", 64)

  defmodule FakeTransport do
    use GenServer

    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

    @impl true
    def init(owner), do: {:ok, %{owner: owner, send_result: :ok}}

    @impl true
    def handle_call({:send_data, data}, _from, state) do
      send(state.owner, {:transport, {:send_data, data}})
      {:reply, state.send_result, state}
    end

    def handle_call({:set_send_result, result}, _from, state),
      do: {:reply, :ok, %{state | send_result: result}}

    def handle_call(call, _from, state) when call in [:done_sending, :close] do
      send(state.owner, {:transport, call})
      {:reply, :ok, state}
    end

    def handle_call(:info, _from, state), do: {:reply, %{transport: :open, status: 200}, state}
  end

  defmodule Harness do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(message, from, state), do: BidiStream.handle_call(message, from, state)

    @impl true
    def handle_info(message, state), do: BidiStream.handle_info(message, state)
  end

  setup do
    transport = start_supervised!({FakeTransport, self()})

    state = %BidiStream{
      session: transport,
      secret_key: "example-secret",
      region: "us-east-1",
      service: "bedrock",
      prior_signature: @seed_signature
    }

    pid = start_supervised!(Supervisor.child_spec({Harness, state}, restart: :temporary))

    %{pid: pid, transport: transport, conn: %BidiStream.Conn{pid: pid, model_id: "probe"}}
  end

  describe "send_event/2" do
    test "sends signed frames chained from the previous signature", %{conn: conn, pid: pid} do
      first = %{"event" => %{"sessionStart" => %{}}}
      second = %{"event" => %{"sessionEnd" => %{}}}

      assert :ok = BidiStream.send_event(conn, first)
      assert_received {:transport, {:send_data, first_frame}}
      first_signature = :sys.get_state(pid).prior_signature

      assert :ok = BidiStream.send_event(conn, second)
      assert_received {:transport, {:send_data, second_frame}}
      second_signature = :sys.get_state(pid).prior_signature

      assert first_signature =~ ~r/^[0-9a-f]{64}$/
      assert second_signature =~ ~r/^[0-9a-f]{64}$/
      assert Enum.uniq([@seed_signature, first_signature, second_signature]) |> length() == 3

      assert inner_event(first_frame) == first
      assert inner_event(second_frame) == second
      assert contains?(first_frame, Base.decode16!(first_signature, case: :lower))
      assert contains?(second_frame, Base.decode16!(second_signature, case: :lower))
    end

    test "keeps the signature chain when the transport rejects a frame", %{
      conn: conn,
      pid: pid,
      transport: transport
    } do
      :ok = GenServer.call(transport, {:set_send_result, {:error, :closed}})

      assert BidiStream.send_event(conn, %{"event" => %{"sessionEnd" => %{}}}) ==
               {:error, :closed}

      assert :sys.get_state(pid).prior_signature == @seed_signature
    end
  end

  describe "transport delegation" do
    test "done_sending/1 and info/1 reach the transport", %{conn: conn} do
      assert :ok = BidiStream.done_sending(conn)
      assert_received {:transport, :done_sending}
      assert BidiStream.info(conn) == %{transport: :open, status: 200}
    end

    test "close/1 closes the transport and stops the client", %{conn: conn, pid: pid} do
      ref = Process.monitor(pid)

      assert :ok = BidiStream.close(conn)
      assert_received {:transport, :close}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end
  end

  describe "next_event/2" do
    test "returns a queued event with the default timeout", %{conn: conn, pid: pid} do
      event = %{"event" => %{"textOutput" => %{"content" => "hi"}}}
      send(pid, {:http2_duplex, self(), {:data, BidiStream.build_inner(event)}})

      assert BidiStream.next_event(conn) == {:ok, event}
    end

    test "returns the transport error to later callers", %{conn: conn, pid: pid} do
      send(pid, {:http2_duplex, self(), {:error, :stream_reset}})

      assert BidiStream.next_event(conn, 0) == {:error, :stream_reset}
      assert BidiStream.next_event(conn, 0) == {:error, :stream_reset}
    end

    test "ignores unrelated messages", %{conn: conn, pid: pid} do
      send(pid, :unrelated)
      event = %{"event" => %{"contentEnd" => %{}}}
      send(pid, {:http2_duplex, self(), {:data, BidiStream.build_inner(event)}})

      assert BidiStream.next_event(conn, 0) == {:ok, event}
    end
  end

  describe "decode_inbound/1" do
    test "keeps undecodable data in the buffer" do
      garbage = <<0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0>>
      assert BidiStream.decode_inbound(garbage) == {[], garbage}
    end
  end

  describe "NovaSonic over the client" do
    test "finish/1 closes open audio, ends the prompt and session, then half-closes", %{
      conn: conn
    } do
      session = %NovaSonic.Session{conn: conn, prompt_name: "p1", audio_content_name: "a1"}

      assert :ok = NovaSonic.finish(session)

      events =
        for _ <- 1..3 do
          assert_received {:transport, {:send_data, frame}}
          inner_event(frame)
        end

      assert events == [
               NovaSonic.content_end("p1", "a1"),
               NovaSonic.prompt_end("p1"),
               NovaSonic.session_end()
             ]

      assert_received {:transport, :done_sending}
    end

    test "close/1 closes the client", %{conn: conn, pid: pid} do
      ref = Process.monitor(pid)

      assert :ok = NovaSonic.close(%NovaSonic.Session{conn: conn, prompt_name: "p1"})
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "session_start/0 uses the default inference configuration" do
      assert NovaSonic.session_start() == %{
               "event" => %{
                 "sessionStart" => %{
                   "inferenceConfiguration" => %{
                     "maxTokens" => 1024,
                     "topP" => 0.9,
                     "temperature" => 0.7
                   }
                 }
               }
             }
    end
  end

  defp inner_event(frame) do
    <<total::big-32, headers_length::big-32, _crc::big-32, _rest::binary>> = frame
    inner = binary_part(frame, 12 + headers_length, total - 16 - headers_length)
    {:ok, [event], <<>>} = AWSEventStream.parse_binary(inner)
    event
  end

  defp contains?(binary, part), do: :binary.match(binary, part) != :nomatch
end

defmodule ReqLLM.Streaming.WebSocketSessionTest do
  use ExUnit.Case, async: true
  alias ReqLLM.Streaming.WebSocketSession, as: Session

  test "binary frames drain before a normal disconnect halts the reader" do
    for reason <- [
          {:local, :normal},
          {:remote, :normal},
          {:remote, :closed},
          :shutdown,
          {:shutdown, :normal}
        ] do
      state = %Session{status: :open}

      assert {:noreply, queued} =
               Session.handle_info(
                 {:web_socket_session, self(), {:frame, {:binary, <<1, 2>>}}},
                 state
               )

      assert {:noreply, closed} =
               Session.handle_info({:web_socket_session, self(), {:disconnected, reason}}, queued)

      assert {:reply, {:error, :closed}, ^closed} =
               Session.handle_call({:await_connected, 100}, nil, closed)

      assert {:reply, {:ok, <<1, 2>>}, empty} =
               Session.handle_call({:next_message, 100}, nil, closed)

      assert {:reply, :halt, ^empty} = Session.handle_call({:next_message, 100}, nil, empty)
    end
  end

  test "connect failures stay visible to senders and readers" do
    state = %Session{}

    assert {:reply, {:error, :not_connected}, ^state} =
             Session.handle_call({:send_text, "test"}, nil, state)

    assert {:noreply, failed} =
             Session.handle_info({:web_socket_session, self(), {:disconnected, :refused}}, state)

    for action <- [{:await_connected, 100}, {:send_text, "data"}, {:next_message, 100}] do
      assert {:reply, {:error, :refused}, ^failed} = Session.handle_call(action, nil, failed)
    end

    assert {:noreply, ^failed} = Session.handle_info(:late, failed)
  end
end

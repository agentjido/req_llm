defmodule ReqLLM.StreamTotalTimeoutTest do
  @moduledoc """
  Characterizes public `stream_text/3` `total_timeout` behavior over a real local
  HTTP/SSE endpoint. The endpoint is a local Bandit server on 127.0.0.1; the request
  is redirected to it with `on_finch_request`, and no provider is contacted.

  Today an expired `total_timeout` does not fail `stream_text/3`. The call returns
  `{:ok, %StreamResponse{}}`, and the first consumption of the stream raises
  `ReqLLM.Error.API.Stream` whose `cause` is `ReqLLM.Error.API.Timeout` with
  `kind: :total`.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Error.API.Timeout
  alias ReqLLM.StreamResponse
  alias ReqLLM.Test.ProviderRegistration

  @total_timeout 1_000
  @model %{provider: :stream_timeout_probe, id: "probe-model"}

  defmodule Provider do
    use ReqLLM.Provider,
      id: :stream_timeout_probe,
      default_base_url: "https://stream-timeout.example/v1"
  end

  defmodule Endpoint do
    @behaviour Plug

    @chunk ~s(data: {"id":"chatcmpl-1","choices":[{"delta":{"content":"Hello"}}]}\n\n)

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      send(Keyword.fetch!(opts, :owner), {:endpoint_hit, Keyword.fetch!(opts, :mode)})
      respond(Keyword.fetch!(opts, :mode), conn)
    end

    defp respond(:finish, conn) do
      conn = start(conn)

      with {:ok, conn} <- Plug.Conn.chunk(conn, @chunk),
           {:ok, conn} <- Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
        conn
      else
        {:error, :closed} -> conn
      end
    end

    defp respond(:silent, conn) do
      Process.sleep(10_000)
      conn
    end

    defp respond(:stall_after_first_chunk, conn) do
      conn = start(conn)

      case Plug.Conn.chunk(conn, @chunk) do
        {:ok, conn} ->
          Process.sleep(10_000)
          conn

        {:error, :closed} ->
          conn
      end
    end

    defp respond(:trickle, conn) do
      conn
      |> start()
      |> trickle()
    end

    defp trickle(conn) do
      case Plug.Conn.chunk(conn, @chunk) do
        {:ok, conn} ->
          Process.sleep(40)
          trickle(conn)

        {:error, :closed} ->
          conn
      end
    end

    defp start(conn) do
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)
    end
  end

  setup do
    ProviderRegistration.register_provider(Provider)
    :ok
  end

  test "an endpoint that stalls after the first chunk fails the stream with a total timeout" do
    redirect = serve(:stall_after_first_chunk)
    started = System.monotonic_time(:millisecond)

    assert {:ok, %StreamResponse{} = response} = stream(redirect)
    call_returned = System.monotonic_time(:millisecond) - started
    assert call_returned < @total_timeout

    assert {:error, %Timeout{kind: :total, timeout: @total_timeout}} = consume(response)
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed >= @total_timeout
    assert elapsed < 10_000
    assert_received {:endpoint_hit, :stall_after_first_chunk}
  end

  test "an endpoint that never answers fails the stream with a total timeout" do
    redirect = serve(:silent)
    {:ok, %StreamResponse{} = response} = stream(redirect)

    assert {:error, %Timeout{kind: :total, timeout: @total_timeout}} = consume(response)
    assert_receive {:endpoint_hit, :silent}, 1_000
  end

  test "a stream that keeps delivering chunks still fails when the whole call outlasts total_timeout" do
    redirect = serve(:trickle)
    {:ok, %StreamResponse{} = response} = stream(redirect)

    assert {:error, %Timeout{kind: :total, timeout: @total_timeout}} =
             consume(response, on_chunk: fn _chunk -> send(self(), :chunk_received) end)

    assert_received :chunk_received
  end

  test "an endpoint that finishes inside the budget completes normally" do
    redirect = serve(:finish)
    {:ok, %StreamResponse{} = response} = stream(redirect)

    assert StreamResponse.text(response) == "Hello"
    assert_receive {:endpoint_hit, :finish}, 1_000
  end

  test "a timed-out stream stops its server and task, and its metadata handle survives at least 500 ms until cancel" do
    redirect = serve(:stall_after_first_chunk)
    baseline = task_count()
    {:links, links_before} = Process.info(self(), :links)

    {:ok, %StreamResponse{} = response} = stream(redirect)
    {:links, links_after} = Process.info(self(), :links)
    started = links_after -- links_before
    server = Enum.find(started, &(initial_call(&1) == {ReqLLM.StreamServer, :init, 1}))
    handle = response.metadata_handle
    assert is_pid(server)
    assert Enum.sort(started) == Enum.sort([server, handle])

    server_ref = Process.monitor(server)
    handle_ref = Process.monitor(handle)

    try do
      assert {:error, %Timeout{kind: :total}} = consume(response)

      assert_receive {:DOWN, ^server_ref, :process, ^server, _reason}, 5_000
      assert eventually(fn -> task_count() <= baseline end)
      refute_receive {:DOWN, ^handle_ref, :process, ^handle, _reason}, 500
    after
      response.cancel.()
    end

    assert_receive {:DOWN, ^handle_ref, :process, ^handle, _reason}, 5_000
  end

  defp stream(redirect, extra \\ []) do
    ReqLLM.stream_text(
      @model,
      "Hello",
      [
        api_key: "test-key",
        on_finch_request: redirect,
        max_retries: 0,
        receive_timeout: 5_000,
        total_timeout: @total_timeout
      ] ++ extra
    )
  end

  defp consume(%StreamResponse{} = response, opts \\ []) do
    on_chunk = Keyword.get(opts, :on_chunk, fn _chunk -> :ok end)
    Enum.each(response.stream, on_chunk)
    {:ok, :completed}
  rescue
    error in ReqLLM.Error.API.Stream -> {:error, error.cause}
  end

  defp serve(mode) do
    server =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, owner: self(), mode: mode},
         port: 0,
         ip: {127, 0, 0, 1},
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)
    fn request -> %{request | scheme: :http, host: "127.0.0.1", port: port} end
  end

  defp initial_call(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> Keyword.get(dictionary, :"$initial_call")
      nil -> nil
    end
  end

  defp task_count, do: length(Task.Supervisor.children(ReqLLM.TaskSupervisor))

  defp eventually(fun, attempts \\ 40) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(25)
        eventually(fun, attempts - 1)
    end
  end
end

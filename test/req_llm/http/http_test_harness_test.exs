defmodule ReqLLM.HTTP.HTTPTestHarnessTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTP.Test, as: HTTPTest

  defmodule AncestorWorker do
    @moduledoc false
    use GenServer

    def start_link(stub_name) do
      GenServer.start_link(__MODULE__, stub_name)
    end

    def perform_request(server, %Request{} = req) do
      GenServer.call(server, {:request, req})
    end

    @impl true
    def init(stub_name) do
      Process.delete(:"$callers")
      {:ok, stub_name}
    end

    @impl true
    def handle_call({:request, req}, _from, stub_name) do
      {:reply, HTTPTest.request(req, stub_name), stub_name}
    end
  end

  describe "start_link/1" do
    test "is idempotent when already started" do
      existing_pid = Process.whereis(HTTPTest)
      assert is_pid(existing_pid)
      assert {:ok, ^existing_pid} = HTTPTest.start_link()
    end
  end

  describe "stub/2 and response builders" do
    test "serves unlimited buffered requests and passes Request struct" do
      HTTPTest.stub(:unlimited_stub, fn %Request{} = req ->
        HTTPTest.json(200, %{method: req.method, url: req.url})
      end)

      req = %Request{method: :post, url: "https://api.example.com/v1/chat/completions"}

      for _ <- 1..3 do
        assert {:ok, %Response{status: 200, headers: headers, body: body}} =
                 HTTPTest.request(req, :unlimited_stub)

        assert headers == [{"content-type", "application/json"}]
        assert Jason.decode!(body) == %{"method" => "post", "url" => req.url}
      end
    end

    test "isolates stubs across concurrent processes sharing the same name" do
      req = %Request{method: :get, url: "https://api.example.com/v1/models"}

      tasks =
        for idx <- 1..8 do
          Task.async(fn ->
            Process.delete(:"$callers")

            HTTPTest.stub(:shared_name, fn _req ->
              HTTPTest.json(%{worker: idx})
            end)

            {:ok, resp} = HTTPTest.request(req, :shared_name)
            Jason.decode!(resp.body)
          end)
        end

      results = Enum.map(tasks, &Task.await/1)
      assert results == Enum.map(1..8, &%{"worker" => &1})
    end

    test "json/1,2,3 supports ergonomic overloads, raw_body, and deduplicated content-type" do
      assert {:ok, %Response{status: 200, headers: h1, body: b1, raw_body: rb1}} =
               HTTPTest.json(%{ok: true})

      assert h1 == [{"content-type", "application/json"}]
      assert b1 == rb1
      assert Jason.decode!(b1) == %{"ok" => true}

      assert {:ok, %Response{status: 202, body: b_status_first, raw_body: rb_status_first}} =
               HTTPTest.json(202, %{accepted: true})

      assert b_status_first == rb_status_first
      assert Jason.decode!(b_status_first) == %{"accepted" => true}

      assert {:ok, %Response{status: 200, headers: h_data_headers, body: b_dh, raw_body: rb_dh}} =
               HTTPTest.json(%{ok: true}, [{"x-request-id", "req-dh"}])

      assert h_data_headers == [{"content-type", "application/json"}, {"x-request-id", "req-dh"}]
      assert b_dh == rb_dh

      assert {:ok, %Response{status: 201, body: b_data_status}} =
               HTTPTest.json(%{created: true}, 201)

      assert Jason.decode!(b_data_status) == %{"created" => true}

      assert {:ok, %Response{status: 201, headers: h2}} =
               HTTPTest.json(201, %{id: "1"}, [{"x-request-id", "req-1"}])

      assert h2 == [{"content-type", "application/json"}, {"x-request-id", "req-1"}]

      assert {:ok, %Response{status: 201, headers: h2_alt}} =
               HTTPTest.json(%{id: "1"}, 201, [{"x-request-id", "req-1"}])

      assert h2_alt == h2

      assert {:ok, %Response{status: 400, headers: h3}} =
               HTTPTest.json(400, %{error: "bad"}, [
                 {"Content-Type", "application/problem+json"},
                 {"X-Trace", "t-1"}
               ])

      assert h3 == [
               {"content-type", "application/problem+json"},
               {"x-trace", "t-1"}
             ]
    end

    test "text/1,2,3 and binary/2,3,4 support ergonomic overloads and populate raw_body" do
      assert {:ok, %Response{status: 200, headers: th1, body: "pong", raw_body: "pong"}} =
               HTTPTest.text("pong")

      assert th1 == [{"content-type", "text/plain"}]

      assert {:ok, %Response{status: 200, headers: th_headers, body: "pong", raw_body: "pong"}} =
               HTTPTest.text("pong", [{"x-ping", "1"}])

      assert th_headers == [{"content-type", "text/plain"}, {"x-ping", "1"}]

      assert {:ok, %Response{status: 404, body: "missing", raw_body: "missing"}} =
               HTTPTest.text("missing", 404)

      assert {:ok, %Response{status: 503, headers: th2} = text_503} =
               HTTPTest.text(503, "unavailable", [{"Content-Type", "text/plain; charset=utf-8"}])

      assert text_503.body == "unavailable"
      assert text_503.raw_body == "unavailable"
      assert th2 == [{"content-type", "text/plain; charset=utf-8"}]

      assert {:ok, %Response{status: 503, headers: ^th2, body: "unavailable"}} =
               HTTPTest.text("unavailable", 503, [{"Content-Type", "text/plain; charset=utf-8"}])

      payload = <<0, 255, 16, 32>>

      assert {:ok, %Response{status: 200, headers: bh1, body: ^payload, raw_body: ^payload}} =
               HTTPTest.binary(payload, "audio/mpeg")

      assert bh1 == [{"content-type", "audio/mpeg"}]

      assert {:ok, %Response{status: 200, headers: bh_no_status} = bin_with_headers} =
               HTTPTest.binary(payload, "audio/mpeg", [{"x-codec", "mp3"}])

      assert bin_with_headers.body == payload
      assert bin_with_headers.raw_body == payload
      assert bh_no_status == [{"content-type", "audio/mpeg"}, {"x-codec", "mp3"}]

      assert {:ok, %Response{status: 206, headers: bh2, body: ^payload, raw_body: ^payload}} =
               HTTPTest.binary(206, payload, "audio/mpeg", [{"accept-ranges", "bytes"}])

      assert bh2 == [{"content-type", "audio/mpeg"}, {"accept-ranges", "bytes"}]
    end
  end

  describe "expect/2,3, verify!/0,1, and fallback behavior" do
    test "consumes expectations in FIFO order and raises on unexpected extra call" do
      req = %Request{method: :post, url: "https://api.example.com/v1/responses"}

      HTTPTest.expect(:ordered_api, fn _req -> HTTPTest.text(500, "first") end)
      HTTPTest.expect(:ordered_api, 2, fn _req -> HTTPTest.text(429, "rate_limited") end)
      HTTPTest.expect(:ordered_api, fn _req -> HTTPTest.json(200, %{done: true}) end)

      assert {:ok, %Response{status: 500, body: "first"}} = HTTPTest.request(req, :ordered_api)

      assert {:ok, %Response{status: 429, body: "rate_limited"}} =
               HTTPTest.request(req, :ordered_api)

      assert {:ok, %Response{status: 429, body: "rate_limited"}} =
               HTTPTest.request(req, :ordered_api)

      assert {:ok, %Response{status: 200}} = HTTPTest.request(req, :ordered_api)
      assert :ok = HTTPTest.verify!(:ordered_api)
      assert :ok = HTTPTest.verify!()

      assert_raise ExUnit.AssertionError, ~r/unexpected extra HTTP request/, fn ->
        HTTPTest.request(req, :ordered_api)
      end
    end

    test "falls back to stub/2 only after all queued expectations are consumed" do
      req = %Request{method: :get, url: "https://api.example.com/v1/status"}

      HTTPTest.stub(:fallback_api, fn _req -> HTTPTest.text(200, "from_stub") end)
      HTTPTest.expect(:fallback_api, 2, fn _req -> HTTPTest.text(202, "from_expect") end)

      assert {:ok, %Response{status: 202, body: "from_expect"}} =
               HTTPTest.request(req, :fallback_api)

      assert {:ok, %Response{status: 202, body: "from_expect"}} =
               HTTPTest.request(req, :fallback_api)

      assert {:ok, %Response{status: 200, body: "from_stub"}} =
               HTTPTest.request(req, :fallback_api)

      assert {:ok, %Response{status: 200, body: "from_stub"}} =
               HTTPTest.request(req, :fallback_api)
    end

    test "verify!/0 and verify!/1 raise ExUnit.AssertionError when expectations remain" do
      req = %Request{method: :post, url: "https://api.example.com/v1/chat"}

      HTTPTest.expect(:pending_api, 2, fn _req -> HTTPTest.text("ok") end)
      assert {:ok, %Response{body: "ok"}} = HTTPTest.request(req, :pending_api)

      expected = ~r/expected :pending_api to be called 1 more time/

      assert_raise ExUnit.AssertionError, expected, fn ->
        HTTPTest.verify!(:pending_api)
      end

      assert_raise ExUnit.AssertionError, expected, fn ->
        HTTPTest.verify!()
      end

      assert {:ok, %Response{body: "ok"}} = HTTPTest.request(req, :pending_api)
      assert :ok = HTTPTest.verify!()
    end

    test "raises ExUnit.AssertionError when no stub or expectation exists" do
      req = %Request{method: :get, url: "https://api.example.com/v1/missing"}

      assert_raise ExUnit.AssertionError, ~r/no ReqLLM\.HTTP\.Test mock or stub found/, fn ->
        HTTPTest.request(req, :nonexistent_stub)
      end
    end
  end

  describe "verify_on_exit!/0,1" do
    setup {HTTPTest, :verify_on_exit!}

    test "succeeds on exit when all expectations are satisfied" do
      req = %Request{method: :post, url: "https://api.example.com/v1/embeddings"}

      HTTPTest.verify_on_exit!(:on_exit_stub)
      HTTPTest.expect(:on_exit_stub, 2, fn _req -> HTTPTest.json(%{embedding: [0.1, 0.2]}) end)

      assert {:ok, %Response{status: 200}} = HTTPTest.request(req, :on_exit_stub)
      assert {:ok, %Response{status: 200}} = HTTPTest.request(req, :on_exit_stub)
    end
  end

  describe "async ownership across $callers, $ancestors, and allow/3" do
    test "resolves $callers across Task.Supervisor.async_nolink on ReqLLM.TaskSupervisor" do
      req = %Request{method: :post, url: "https://api.example.com/v1/chat/completions"}

      HTTPTest.expect(:task_sup_stub, 2, fn %Request{url: url} ->
        HTTPTest.json(%{resolved_from: url})
      end)

      outer_task =
        Task.Supervisor.async_nolink(ReqLLM.TaskSupervisor, fn ->
          {:ok, first} = HTTPTest.request(req, :task_sup_stub)

          inner_task =
            Task.Supervisor.async_nolink(ReqLLM.TaskSupervisor, fn ->
              HTTPTest.request(req, :task_sup_stub)
            end)

          {:ok, second} = Task.await(inner_task)
          {first, second}
        end)

      {%Response{status: 200, body: b1}, %Response{status: 200, body: b2}} =
        Task.await(outer_task)

      assert Jason.decode!(b1) == %{"resolved_from" => req.url}
      assert Jason.decode!(b2) == %{"resolved_from" => req.url}
      assert :ok = HTTPTest.verify!(:task_sup_stub)
    end

    test "resolves $ancestors across linked GenServer processes" do
      req = %Request{method: :get, url: "https://api.example.com/v1/files"}
      HTTPTest.expect(:ancestor_stub, fn _req -> HTTPTest.text("via_ancestor") end)

      {:ok, worker} = AncestorWorker.start_link(:ancestor_stub)
      on_exit(fn -> if Process.alive?(worker), do: GenServer.stop(worker) end)

      assert {:ok, %Response{status: 200, body: "via_ancestor"}} =
               AncestorWorker.perform_request(worker, req)

      assert :ok = HTTPTest.verify!(:ancestor_stub)
    end

    test "resolves explicit allow/3 across unlinked spawned processes and their child tasks" do
      test_pid = self()
      req = %Request{method: :post, url: "https://api.example.com/v1/messages"}

      worker_pid =
        spawn(fn ->
          receive do
            :go ->
              direct = HTTPTest.request(req, :allowed_stub)

              child =
                Task.Supervisor.async_nolink(ReqLLM.TaskSupervisor, fn ->
                  HTTPTest.request(req, :allowed_stub)
                end)

              nested = Task.await(child)
              send(test_pid, {:worker_results, direct, nested})
          end
        end)

      assert :ok = HTTPTest.allow(:allowed_stub, test_pid, worker_pid)
      HTTPTest.expect(:allowed_stub, 2, fn _req -> HTTPTest.text("via_allow") end)

      send(worker_pid, :go)

      assert_receive {:worker_results, {:ok, %Response{body: "via_allow"}},
                      {:ok, %Response{body: "via_allow"}}},
                     1_000

      assert :ok = HTTPTest.verify!(:allowed_stub)
    end

    test "guards lazy allow/3 PID resolvers that raise or throw without crashing server" do
      test_pid = self()
      server_before = Process.whereis(HTTPTest)
      req = %Request{method: :get, url: "https://api.example.com/v1/lazy"}

      worker_pid =
        spawn(fn ->
          receive do
            :go ->
              send(test_pid, {:lazy_result, HTTPTest.request(req, :lazy_guarded_stub)})
          end
        end)

      assert :ok = HTTPTest.allow(:lazy_guarded_stub, test_pid, fn -> raise "resolver boom" end)
      assert :ok = HTTPTest.allow(:lazy_guarded_stub, test_pid, fn -> throw(:resolver_throw) end)
      assert :ok = HTTPTest.allow(:lazy_guarded_stub, test_pid, fn -> worker_pid end)
      HTTPTest.expect(:lazy_guarded_stub, fn _req -> HTTPTest.text("lazy_ok") end)

      send(worker_pid, :go)

      assert_receive {:lazy_result, {:ok, %Response{body: "lazy_ok", raw_body: "lazy_ok"}}}, 1_000
      assert Process.whereis(HTTPTest) == server_before
      assert :ok = HTTPTest.verify!(:lazy_guarded_stub)
    end
  end

  describe "stream/4, sse/1,2,3, and transport_error/1" do
    test "delivers status, headers, and SSE chunks from a list or lazy Stream" do
      req = %Request{method: :post, url: "https://api.example.com/v1/chat/completions"}

      frames = [
        "data: {\"delta\":\"Hello\"}\n\n",
        "data: {\"delta\":\" world\"}\n\n",
        "data: [DONE]\n\n"
      ]

      HTTPTest.expect(:sse_stub, fn _req ->
        HTTPTest.sse(frames, 200, [{"x-request-id", "sse-1"}])
      end)

      HTTPTest.expect(:sse_stub, fn _req ->
        lazy_stream = Stream.map(1..2, &"data: chunk-#{&1}\n\n")
        HTTPTest.sse(lazy_stream)
      end)

      collect = fn event, acc -> [event | acc] end

      assert {:ok, rev_events_1} = HTTPTest.stream(req, :sse_stub, [], collect)

      assert Enum.reverse(rev_events_1) == [
               {:status, 200},
               {:headers, [{"content-type", "text/event-stream"}, {"x-request-id", "sse-1"}]},
               {:data, "data: {\"delta\":\"Hello\"}\n\n"},
               {:data, "data: {\"delta\":\" world\"}\n\n"},
               {:data, "data: [DONE]\n\n"}
             ]

      assert {:ok, rev_events_2} = HTTPTest.stream(req, :sse_stub, [], collect)

      assert Enum.reverse(rev_events_2) == [
               {:status, 200},
               {:headers, [{"content-type", "text/event-stream"}]},
               {:data, "data: chunk-1\n\n"},
               {:data, "data: chunk-2\n\n"}
             ]

      assert :ok = HTTPTest.verify!(:sse_stub)
    end

    test "streams buffered Response structs with binary, empty, or JSON map bodies" do
      req = %Request{method: :post, url: "https://api.example.com/v1/stream"}
      collect = fn event, acc -> [event | acc] end

      HTTPTest.expect(:buffered_stream_stub, fn _req ->
        HTTPTest.json(401, %{error: "unauthorized"})
      end)

      HTTPTest.expect(:buffered_stream_stub, fn _req ->
        {:ok, %Response{status: 204, headers: [], body: ""}}
      end)

      HTTPTest.expect(:buffered_stream_stub, fn _req ->
        resp = %Response{
          status: 200,
          headers: [{"content-type", "application/json"}],
          body: %{"ok" => true}
        }

        {:ok, resp}
      end)

      assert {:ok, rev1} = HTTPTest.stream(req, :buffered_stream_stub, [], collect)

      assert Enum.reverse(rev1) == [
               {:status, 401},
               {:headers, [{"content-type", "application/json"}]},
               {:data, "{\"error\":\"unauthorized\"}"}
             ]

      assert {:ok, rev2} = HTTPTest.stream(req, :buffered_stream_stub, [], collect)
      assert Enum.reverse(rev2) == [{:status, 204}, {:headers, []}]

      assert {:ok, rev3} = HTTPTest.stream(req, :buffered_stream_stub, [], collect)

      assert Enum.reverse(rev3) == [
               {:status, 200},
               {:headers, [{"content-type", "application/json"}]},
               {:data, "{\"ok\":true}"}
             ]
    end

    test "transport_error/1 returns Mint.TransportError for both request/2 and stream/4" do
      req = %Request{method: :post, url: "https://api.example.com/v1/chat/completions"}

      HTTPTest.stub(:err_stub, fn _req ->
        HTTPTest.transport_error(:econnrefused)
      end)

      assert {:error, %Mint.TransportError{reason: :econnrefused}} =
               HTTPTest.request(req, :err_stub)

      assert {:error, %Mint.TransportError{reason: :econnrefused}} =
               HTTPTest.stream(req, :err_stub, :unused_acc, fn _event, _acc ->
                 flunk("stream callback should not run on transport_error")
               end)
    end
  end

  describe "process-exit ETS cleanup" do
    test "cleans up stubs, expectations, and allowances when owner process exits" do
      parent = self()

      allowed_worker =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> send(allowed_worker, :stop) end)

      owner_pid =
        spawn(fn ->
          HTTPTest.stub(:ephemeral_stub, fn _req -> HTTPTest.text("temp") end)
          HTTPTest.expect(:ephemeral_stub, 2, fn _req -> HTTPTest.text("temp_expect") end)
          HTTPTest.allow(:ephemeral_stub, self(), allowed_worker)
          send(parent, :registered)

          receive do
            :exit_now -> :ok
          end
        end)

      ref = Process.monitor(owner_pid)
      assert_receive :registered, 1_000

      assert :ets.lookup(HTTPTest.entries_table(), {owner_pid, :ephemeral_stub}) != []

      assert :ets.lookup(HTTPTest.allowances_table(), {allowed_worker, :ephemeral_stub}) == [
               {{allowed_worker, :ephemeral_stub}, owner_pid}
             ]

      send(owner_pid, :exit_now)
      assert_receive {:DOWN, ^ref, :process, ^owner_pid, :normal}, 1_000
      _ = :sys.get_state(HTTPTest)

      assert :ets.lookup(HTTPTest.entries_table(), {owner_pid, :ephemeral_stub}) == []
      assert :ets.lookup(HTTPTest.allowances_table(), {allowed_worker, :ephemeral_stub}) == []
    end
  end
end

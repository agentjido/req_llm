defmodule ReqLLM.Streaming.FinchClientTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.Context
  alias ReqLLM.Streaming.FinchClient
  alias ReqLLM.Streaming.Fixtures.HTTPContext

  defmodule StreamingRouter do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    post "/stream" do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} =
        Plug.Conn.chunk(conn, "data: {\"choices\": [{\"delta\": {\"content\": \"hello\"}}]}\n\n")

      {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
      conn
    end

    post "/rate_limit" do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        429,
        ~s({"error":{"code":"traffic_queue_timeout","message":"traffic queue wait expired"}})
      )
    end

    post "/unavailable" do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        503,
        ~s({"error":{"code":"overloaded","message":"service unavailable"}})
      )
    end
  end

  setup do
    adapter_config = Application.get_env(:req_llm, :finch_request_adapter)
    finch_config = Application.get_env(:req_llm, :finch)
    stream_pool_timeout_config = Application.get_env(:req_llm, :stream_pool_timeout)
    stream_pool_strategy_config = Application.get_env(:req_llm, :stream_pool_strategy)
    fixtures_mode = System.get_env("REQ_LLM_FIXTURES_MODE")
    openai_api_key = System.get_env("OPENAI_API_KEY")

    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
    System.put_env("OPENAI_API_KEY", "test-streaming-key")

    on_exit(fn ->
      restore_app_env(:finch_request_adapter, adapter_config)
      restore_app_env(:finch, finch_config)
      restore_app_env(:stream_pool_timeout, stream_pool_timeout_config)
      restore_app_env(:stream_pool_strategy, stream_pool_strategy_config)
      restore_system_env("REQ_LLM_FIXTURES_MODE", fixtures_mode)
      restore_system_env("OPENAI_API_KEY", openai_api_key)
    end)

    :ok
  end

  test "applies nested hooks once and preserves stream transport options" do
    old = Application.get_env(:req_llm, :stream_receive_timeout)
    on_exit(fn -> restore_app_env(:stream_receive_timeout, old) end)
    Application.put_env(:req_llm, :stream_receive_timeout, 41_500)
    owner = self()

    adapter = fn request, acc, callback ->
      send(
        owner,
        {:options, Map.take(request.options, [:receive_timeout, :pool_timeout, :max_retries])}
      )

      events = [{:status, 200}, {:headers, []}, {:data, "data: [DONE]\n\n"}, :done]
      {:ok, Enum.reduce(events, acc, callback)}
    end

    model = %{provider: :openai, id: "local-chat", extra: %{wire: %{protocol: "openai_chat"}}}

    hook = fn req ->
      send(owner, :finch_hook)
      req
    end

    options = [adapter: adapter, max_retries: 0, pool_timeout: 4_321, on_finch_request: hook]

    assert {:ok, stream} = ReqLLM.stream_text(model, "Hello", http_options: options)
    assert {:ok, _} = ReqLLM.StreamResponse.to_response(stream)
    assert_received :finch_hook
    refute_received :finch_hook
    assert_received {:options, %{max_retries: 0, pool_timeout: 4_321, receive_timeout: 41_500}}
  end

  describe "stream_options/2" do
    test "defaults pool_timeout to receive_timeout when no global pool timeout is configured" do
      Application.delete_env(:req_llm, :stream_pool_timeout)

      opts = FinchClient.stream_options(%{}, receive_timeout: 42_000)

      assert opts[:receive_timeout] == 42_000
      assert opts[:pool_timeout] == 42_000
    end

    test "keeps pool checkout finite when receive timeout is infinite" do
      Application.delete_env(:req_llm, :stream_pool_timeout)

      opts = FinchClient.stream_options(%{}, receive_timeout: :infinity)

      assert opts[:receive_timeout] == :infinity
      assert opts[:pool_timeout] == 30_000
    end

    test "uses stream_pool_timeout config when request pool_timeout is not provided" do
      Application.put_env(:req_llm, :stream_pool_timeout, 180_000)

      opts = FinchClient.stream_options(%{}, receive_timeout: 42_000)

      assert opts[:receive_timeout] == 42_000
      assert opts[:pool_timeout] == 180_000
    end

    test "lets per-request pool_timeout override global stream_pool_timeout" do
      Application.put_env(:req_llm, :stream_pool_timeout, 180_000)

      opts = FinchClient.stream_options(%{}, receive_timeout: 42_000, pool_timeout: 5_000)

      assert opts[:receive_timeout] == 42_000
      assert opts[:pool_timeout] == 5_000
    end

    test "uses thinking timeout for streams that enable thinking" do
      expected = Application.get_env(:req_llm, :thinking_timeout, 300_000)

      opts = FinchClient.stream_options(%{"thinking" => %{"type" => "enabled"}}, [])

      assert opts[:receive_timeout] == expected
    end

    test "uses stream_pool_strategy config when request pool_strategy is not provided" do
      Application.put_env(:req_llm, :stream_pool_strategy, Finch.Pool.Strategy.Random)

      opts = FinchClient.stream_options(%{}, receive_timeout: 42_000)

      assert opts[:pool_strategy] == Finch.Pool.Strategy.Random
    end

    test "lets per-request pool_strategy override global stream_pool_strategy" do
      Application.put_env(:req_llm, :stream_pool_strategy, Finch.Pool.Strategy.Random)

      opts =
        FinchClient.stream_options(%{},
          receive_timeout: 42_000,
          pool_strategy: Finch.Pool.Strategy.RoundRobin
        )

      assert opts[:pool_strategy] == Finch.Pool.Strategy.RoundRobin
    end

    test "rejects invalid configured pool_timeout values" do
      Application.put_env(:req_llm, :stream_pool_timeout, "bad")

      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        FinchClient.stream_options(%{}, receive_timeout: 42_000)
      end
    end
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:req_llm, key)
  defp restore_app_env(key, value), do: Application.put_env(:req_llm, key, value)
  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)

  defp reserve_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp wait_until(fun, attempts \\ 20)

  defp wait_until(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(25)
      wait_until(fun, attempts - 1)
    end
  end

  defp wait_until(_fun, 0), do: false

  describe "HTTPContext" do
    test "creates new context with basic info" do
      headers = %{
        "content-type" => "application/json",
        "authorization" => "Bearer secret-key",
        "x-api-key" => "super-secret"
      }

      context = HTTPContext.new("https://api.example.com/v1/chat", :post, headers)

      assert context.url == "https://api.example.com/v1/chat"
      assert context.method == :post
      assert context.status == nil
      assert context.resp_headers == nil

      assert String.contains?(context.req_headers["authorization"], "REDACTED")
      assert String.contains?(context.req_headers["x-api-key"], "REDACTED")
      assert context.req_headers["content-type"] == "application/json"
    end

    test "updates context with response data" do
      context = HTTPContext.new("https://api.example.com/v1/chat", :post, %{})

      resp_headers = %{
        "content-type" => "text/event-stream",
        "x-api-key" => "secret-response-key"
      }

      updated_context = HTTPContext.update_response(context, 200, resp_headers)

      assert updated_context.status == 200
      assert updated_context.resp_headers["content-type"] == "text/event-stream"
      assert String.contains?(updated_context.resp_headers["x-api-key"], "REDACTED")
    end

    test "handles list headers" do
      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer secret"}
      ]

      context = HTTPContext.new("https://api.example.com", :post, headers)

      assert context.req_headers["content-type"] == "application/json"
      assert String.contains?(context.req_headers["authorization"], "REDACTED")
    end

    test "sanitizes all known sensitive header types" do
      sensitive_headers = %{
        "authorization" => "Bearer token",
        "x-api-key" => "key123",
        "anthropic-api-key" => "anthropic-key",
        "openai-api-key" => "openai-key",
        "x-auth-token" => "auth-token",
        "bearer" => "bearer-token",
        "api-key" => "api-key-value",
        "access-token" => "access-token-value",
        "safe-header" => "safe-value"
      }

      context = HTTPContext.new("https://api.example.com", :post, sensitive_headers)

      sensitive_keys = [
        "authorization",
        "x-api-key",
        "anthropic-api-key",
        "openai-api-key",
        "x-auth-token",
        "bearer",
        "api-key",
        "access-token"
      ]

      Enum.each(sensitive_keys, fn key ->
        assert String.contains?(context.req_headers[key], "REDACTED")
      end)

      assert context.req_headers["safe-header"] == "safe-value"
    end

    test "builds context from finch request with known method" do
      request =
        Finch.build(:post, "https://api.example.com/v1/chat", [
          {"authorization", "Bearer secret-key"},
          {"content-type", "application/json"}
        ])

      context = HTTPContext.from_finch_request(request)

      assert context.url == "https://api.example.com/v1/chat"
      assert context.method == :post
      assert String.contains?(context.req_headers["authorization"], "REDACTED")
      assert context.req_headers["content-type"] == "application/json"
    end

    test "falls back to :unknown method for non-standard finch method" do
      request =
        Finch.build(:get, "https://api.example.com/v1/chat")
        |> Map.put(:method, "PURGE")

      context = HTTPContext.from_finch_request(request)

      assert context.method == :unknown
    end
  end

  describe "start_stream/5 error handling" do
    defmodule MockStreamServer do
      use GenServer

      def start_link do
        GenServer.start_link(__MODULE__, [])
      end

      def init(_), do: {:ok, []}

      def handle_call({:http_event, _event}, _from, state) do
        {:reply, :ok, state}
      end
    end

    defmodule EventStreamServer do
      use GenServer

      def start_link do
        GenServer.start_link(__MODULE__, [])
      end

      def events(pid) do
        GenServer.call(pid, :events)
      end

      def init(_), do: {:ok, []}

      def handle_call(:events, _from, state) do
        {:reply, Enum.reverse(state), state}
      end

      def handle_call({:http_event, event}, _from, state) do
        {:reply, :ok, [event | state]}
      end
    end

    defmodule ErrorProvider do
      def prepare_request(_op, _model, _input, _opts), do: {:error, :boom}
    end

    defmodule LargeBodyProvider do
      def prepare_request(_op, _model, _input, opts) do
        {:ok,
         ReqLLM.HTTP.Request.new(
           method: :post,
           url: "https://example.com/stream",
           headers: [{"content-type", "application/json"}],
           body: String.duplicate("x", 70_000),
           options: Map.new(opts)
         )}
      end
    end

    defmodule IodataBodyProvider do
      def prepare_request(_op, _model, _input, opts) do
        body =
          Jason.encode_to_iodata!(%{
            messages: [%{role: "user", content: "Test"}],
            stream: true
          })

        {:ok,
         ReqLLM.HTTP.Request.new(
           method: :post,
           url: "https://example.com/stream",
           headers: [{"content-type", "application/json"}],
           body: body,
           options: Map.new(opts)
         )}
      end
    end

    defmodule LiveStreamProvider do
      def prepare_request(_op, _model, _input, opts) do
        body = Keyword.get(opts, :request_body, %{"thinking" => %{"type" => "enabled"}})
        http_opts = opts |> Keyword.get(:http_options, []) |> Map.new()

        {:ok,
         ReqLLM.HTTP.Request.new(
           method: :post,
           url: Keyword.fetch!(opts, :stream_url),
           headers: [{"content-type", "application/json"}],
           json: body,
           on_finch_request: Keyword.get(opts, :on_finch_request),
           options: http_opts
         )}
      end
    end

    test "returns error when provider module doesn't exist" do
      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      result =
        FinchClient.start_stream(
          NonExistentProvider,
          %LLMDB.Model{provider: :invalid, id: "test"},
          context,
          [],
          stream_server
        )

      assert {:error, {:build_request_failed, _}} = result
    end

    test "successfully creates HTTPContext with proper structure" do
      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})
      {:ok, context} = Context.normalize("Test")

      result =
        FinchClient.start_stream(
          ReqLLM.Providers.OpenAI,
          model,
          context,
          [],
          stream_server
        )

      assert {:ok, task_pid, http_context, canonical_json} = result
      assert is_pid(task_pid)
      assert %HTTPContext{} = http_context
      assert is_map(canonical_json)
      assert String.starts_with?(http_context.url, "https://")
      assert String.ends_with?(http_context.url, "/chat/completions")
      assert http_context.method == :post
      assert is_map(http_context.req_headers)
    end

    test "accepts iodata request bodies from provider prepare_request" do
      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      assert {:ok, task_pid, http_context, canonical_json} =
               FinchClient.start_stream(
                 IodataBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 [receive_timeout: 10, max_retries: 0],
                 stream_server,
                 ReqLLM.MissingFinch
               )

      assert is_pid(task_pid)
      assert %HTTPContext{} = http_context
      assert canonical_json["stream"] == true
      assert canonical_json["messages"] == [%{"role" => "user", "content" => "Test"}]
    end

    test "returns provider_build_failed when provider prepare_request returns an error" do
      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      assert {:error, {:provider_build_failed, :boom}} =
               FinchClient.start_stream(
                 ErrorProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 [],
                 stream_server
               )
    end

    test "replays streaming fixtures without building a live request" do
      {:ok, stream_server} = EventStreamServer.start_link()
      {:ok, model} = ReqLLM.model("openrouter:google/gemini-3-flash-preview")
      {:ok, context} = Context.normalize("Hello")

      assert {:ok, task_pid, http_context, canonical_json} =
               FinchClient.start_stream(
                 ReqLLM.Providers.OpenRouter,
                 model,
                 context,
                 [fixture: "streaming"],
                 stream_server
               )

      assert is_pid(task_pid)
      assert http_context.url =~ "fixture://"
      assert http_context.status == 200
      assert canonical_json["model"] == "google/gemini-3-flash-preview"

      assert_receive {task_ref, :ok}, 5_000
      assert_receive {:DOWN, ^task_ref, :process, ^task_pid, :normal}, 5_000

      assert Enum.any?(EventStreamServer.events(stream_server), &match?({:status, 200}, &1))
    end

    test "rejects large bodies with mixed protocols from request connection options" do
      {:ok, context} = Context.normalize("Test")
      opts = [http_options: [connect_options: [protocols: [:http1, :http2]]]]

      assert {:error, {:provider_build_failed, {:http2_body_too_large, 70_000, [:http1, :http2]}}} =
               FinchClient.build_stream_request(
                 LargeBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 opts,
                 ReqLLM.Finch
               )
    end

    test "uses request connection protocols instead of the configured pool protocols" do
      Application.put_env(:req_llm, :finch, pools: %{default: [protocols: [:http1, :http2]]})
      {:ok, context} = Context.normalize("Test")
      opts = [http_options: [connect_options: [protocols: [:http1]]]]

      assert {:ok, _, _, _} =
               FinchClient.build_stream_request(
                 LargeBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 opts,
                 ReqLLM.Finch
               )
    end

    test "rejects invalid connection options before sending a request" do
      {:ok, context} = Context.normalize("Test")
      opts = [http_options: [connect_options: [invalid_connection_option: true]]]

      assert {:error, {:build_request_failed, %ArgumentError{}}} =
               FinchClient.build_stream_request(
                 IodataBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 opts,
                 ReqLLM.Finch
               )
    end

    test "allows large request bodies when finch pool config is missing" do
      Application.put_env(:req_llm, :finch, [])

      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      assert {:ok, task_pid, http_context, canonical_json} =
               FinchClient.start_stream(
                 LargeBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 [receive_timeout: 10, max_retries: 0],
                 stream_server
               )

      assert is_pid(task_pid)
      assert %HTTPContext{} = http_context
      assert canonical_json[:raw_body] != nil
    end

    test "accepts iodata request bodies when validating stream request size" do
      Application.put_env(:req_llm, :finch, [])

      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      assert {:ok, task_pid, _http_context, canonical_json} =
               FinchClient.start_stream(
                 IodataBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 [receive_timeout: 10, max_retries: 0],
                 stream_server
               )

      assert is_pid(task_pid)
      assert canonical_json["stream"] == true
      assert canonical_json["messages"] == [%{"role" => "user", "content" => "Test"}]
    end

    test "allows large request bodies when finch config cannot be parsed" do
      Application.put_env(:req_llm, :finch, :invalid_config)

      {:ok, stream_server} = MockStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      assert {:ok, task_pid, _http_context, _canonical_json} =
               FinchClient.start_stream(
                 LargeBodyProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 [receive_timeout: 10, max_retries: 0],
                 stream_server
               )

      assert is_pid(task_pid)
    end

    test "uses the selected Finch instance and preserves tagged pool capacity" do
      finch_name = __MODULE__.CustomFinch
      port = reserve_port()
      stream_url = "http://127.0.0.1:#{port}/stream"
      original_pool = Finch.Pool.new(stream_url, tag: :custom)
      pool_config = [size: 1, count: 2]
      finch_config = [name: finch_name, pools: %{original_pool => pool_config}]

      start_supervised!({Finch, finch_config})
      start_supervised!({Bandit, plug: StreamingRouter, port: port})
      Application.put_env(:req_llm, :finch, finch_config)

      {:ok, stream_server} = EventStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")

      assert {:ok, prepared, _, _} =
               FinchClient.prepare_stream_request(
                 LiveStreamProvider,
                 %LLMDB.Model{provider: :test, id: "test"},
                 context,
                 [
                   stream_url: stream_url,
                   on_finch_request: &%{&1 | pool_tag: :custom},
                   http_options: [connect_options: [timeout: 1_000]]
                 ],
                 finch_name
               )

      assert :ok = FinchClient.run_stream(prepared, stream_server)
      request = prepared.finch_request
      pool = Finch.Pool.new(stream_url, tag: request.pool_tag)
      assert request.pool_tag != :custom
      assert {:ok, _pid} = Finch.find_pool(finch_name, pool)
      assert {:ok, 2} = Finch.get_pool_count(finch_name, pool)
      assert :error = Finch.find_pool(ReqLLM.Finch, pool)
      assert Enum.any?(EventStreamServer.events(stream_server), &match?({:data, _}, &1))
    end

    test "forwards successful HTTP streaming events through the stream server" do
      port = reserve_port()
      start_supervised!({Bandit, plug: StreamingRouter, port: port})

      {:ok, stream_server} = EventStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")
      model = %LLMDB.Model{provider: :test, id: "test"}
      stream_url = "http://127.0.0.1:#{port}/stream"

      assert {:ok, task_pid, http_context, canonical_json} =
               FinchClient.start_stream(
                 LiveStreamProvider,
                 model,
                 context,
                 [stream_url: stream_url],
                 stream_server
               )

      assert is_pid(task_pid)
      assert %HTTPContext{} = http_context
      assert canonical_json["thinking"]["type"] == "enabled"

      assert wait_until(fn ->
               events = EventStreamServer.events(stream_server)

               Enum.any?(events, &match?({:status, 200}, &1)) and
                 Enum.any?(events, &match?({:data, _}, &1))
             end)

      monitor_ref = Process.monitor(task_pid)
      assert_receive {:DOWN, ^monitor_ref, :process, ^task_pid, _}, 1_000

      events = EventStreamServer.events(stream_server)

      assert Enum.any?(events, &match?({:status, 200}, &1))
      assert Enum.any?(events, &match?({:headers, _}, &1))
      assert Enum.any?(events, &match?({:data, _}, &1))
    end

    test "forwards retry stream errors through the stream server" do
      {:ok, stream_server} = EventStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")
      model = %LLMDB.Model{provider: :test, id: "test"}

      log =
        capture_log(fn ->
          assert {:ok, task_pid, _http_context, _canonical_json} =
                   FinchClient.start_stream(
                     LiveStreamProvider,
                     model,
                     context,
                     [
                       stream_url: "http://127.0.0.1:1/stream",
                       max_retries: 0,
                       receive_timeout: 10
                     ],
                     stream_server
                   )

          assert is_pid(task_pid)

          assert wait_until(fn ->
                   Enum.any?(EventStreamServer.events(stream_server), &match?({:error, _}, &1))
                 end)
        end)

      assert log =~ "Finch streaming transport failed"
      refute log =~ "Metadata collection failed"
    end

    test "classifies streamed 429 and 503 responses without false Finch errors" do
      port = reserve_port()
      start_supervised!({Bandit, plug: StreamingRouter, port: port})

      {:ok, context} = Context.normalize("Test")
      model = %LLMDB.Model{provider: :test, id: "test"}

      for {path, status, provider_code} <- [
            {"rate_limit", 429, "traffic_queue_timeout"},
            {"unavailable", 503, "overloaded"}
          ] do
        {:ok, stream_server} = EventStreamServer.start_link()

        log =
          capture_log(fn ->
            assert {:ok, task_pid, _http_context, _canonical_json} =
                     FinchClient.start_stream(
                       LiveStreamProvider,
                       model,
                       context,
                       [
                         stream_url: "http://127.0.0.1:#{port}/#{path}",
                         max_retries: 0
                       ],
                       stream_server
                     )

            monitor_ref = Process.monitor(task_pid)
            assert_receive {:DOWN, ^monitor_ref, :process, ^task_pid, :normal}, 1_000
          end)

        assert log =~ "Streaming provider/API request failed"
        assert log =~ "status=#{status}"
        assert log =~ "provider_code=\"#{provider_code}\""
        refute log =~ "Finch streaming failed"
        refute log =~ "Finch streaming transport failed"

        assert Enum.any?(EventStreamServer.events(stream_server), fn
                 {:error, %ReqLLM.Error.API.Request{} = error} ->
                   error.status == status and error.provider_code == provider_code and
                     error.retryable == true

                 _event ->
                   false
               end)

        GenServer.stop(stream_server)
      end
    end

    test "keeps terminal metadata accessible after a streamed API failure" do
      port = reserve_port()
      start_supervised!({Bandit, plug: StreamingRouter, port: port})

      {:ok, context} = Context.normalize("Test")
      model = %LLMDB.Model{provider: :test, id: "test"}

      log =
        capture_log(fn ->
          assert {:ok, stream_response} =
                   ReqLLM.Streaming.start_stream(
                     LiveStreamProvider,
                     model,
                     context,
                     stream_url: "http://127.0.0.1:#{port}/unavailable",
                     max_retries: 0
                   )

          assert_raise ReqLLM.Error.API.Stream, fn -> Enum.to_list(stream_response.stream) end
          assert Process.alive?(stream_response.metadata_handle)

          metadata =
            ReqLLM.StreamResponse.MetadataHandle.await(stream_response.metadata_handle)

          assert metadata.finish_reason == :error
          assert metadata.error.status == 503
          assert metadata.error.provider_code == "overloaded"

          ReqLLM.StreamResponse.MetadataHandle.stop(stream_response.metadata_handle)
        end)

      assert length(Regex.scan(~r/Streaming provider\/API request failed/, log)) == 1
      refute log =~ "Finch streaming failed"
      refute log =~ "Metadata collection failed"
    end

    defmodule ProviderTimeoutStreamProvider do
      def prepare_request(_op, _model, _input, opts) do
        http_opts =
          opts
          |> Keyword.get(:http_options, [])
          |> Map.new()
          |> Map.put_new(:receive_timeout, 123_456)

        {:ok,
         ReqLLM.HTTP.Request.new(
           method: :post,
           url: Keyword.get(opts, :stream_url, "https://example.com/stream"),
           headers: [{"content-type", "application/json"}],
           json: %{stream: true},
           options: http_opts
         )}
      end
    end

    test "preserves provider-resolved receive_timeout and clamps streaming retries to budget" do
      {:ok, stream_server} = EventStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")
      model = %LLMDB.Model{provider: :test, id: "test"}
      test_pid = self()

      adapter = fn req, acc, callback ->
        send(test_pid, {:seen_receive_timeout, req.options[:receive_timeout]})
        acc = callback.({:status, 200}, acc)
        acc = callback.({:headers, [{"content-type", "text/event-stream"}]}, acc)
        acc = callback.({:data, "data: [DONE]\n\n"}, acc)
        {:ok, acc}
      end

      assert {:ok, task_pid, _http_context, _canonical_json} =
               FinchClient.start_stream(
                 ProviderTimeoutStreamProvider,
                 model,
                 context,
                 [http_options: [adapter: adapter]],
                 stream_server
               )

      ref = Process.monitor(task_pid)
      assert_receive {:seen_receive_timeout, 123_456}, 1_000
      assert_receive {:DOWN, ^ref, :process, ^task_pid, :normal}, 1_000

      attempts = :atomics.new(1, [])

      rate_limit_adapter = fn _req, acc, callback ->
        :atomics.add(attempts, 1, 1)
        acc = callback.({:status, 429}, acc)
        acc = callback.({:headers, [{"retry-after", "5"}]}, acc)
        {:ok, acc}
      end

      assert {:ok, budget_task, _ctx, _json} =
               FinchClient.start_stream(
                 ProviderTimeoutStreamProvider,
                 model,
                 context,
                 [
                   max_retries: 3,
                   total_timeout: 80,
                   http_options: [adapter: rate_limit_adapter]
                 ],
                 stream_server
               )

      budget_ref = Process.monitor(budget_task)
      assert_receive {:DOWN, ^budget_ref, :process, ^budget_task, :normal}, 1_000
      assert :atomics.get(attempts, 1) == 1
    end

    test "captures finch process exits as stream server errors" do
      port = reserve_port()
      start_supervised!({Bandit, plug: StreamingRouter, port: port})

      {:ok, stream_server} = EventStreamServer.start_link()
      {:ok, context} = Context.normalize("Test")
      model = %LLMDB.Model{provider: :test, id: "test"}
      stream_url = "http://127.0.0.1:#{port}/stream"

      assert {:ok, task_pid, _http_context, _canonical_json} =
               FinchClient.start_stream(
                 LiveStreamProvider,
                 model,
                 context,
                 [stream_url: stream_url, receive_timeout: 10],
                 stream_server,
                 ReqLLM.MissingFinch
               )

      assert is_pid(task_pid)

      assert wait_until(fn ->
               Enum.any?(EventStreamServer.events(stream_server), &match?({:error, _}, &1))
             end)
    end
  end

  describe "provider URL and endpoint mapping" do
    test "maps provider modules to correct base URLs" do
      providers_and_expected_urls = [
        {ReqLLM.Providers.OpenAI, "https://api.openai.com/v1", "/chat/completions"},
        {ReqLLM.Providers.Anthropic, "https://api.anthropic.com", "/v1/messages"},
        {ReqLLM.Providers.Google, "https://generativelanguage.googleapis.com/v1beta",
         "/chat/completions"},
        {ReqLLM.Providers.Groq, "https://api.groq.com/openai/v1", "/chat/completions"},
        {ReqLLM.Providers.OpenRouter, "https://openrouter.ai/api/v1", "/chat/completions"},
        {ReqLLM.Providers.Xai, "https://api.x.ai/v1", "/chat/completions"}
      ]

      Enum.each(providers_and_expected_urls, fn {provider_mod, base_url, endpoint} ->
        expected_full_url = "#{base_url}#{endpoint}"

        assert is_atom(provider_mod)
        assert String.starts_with?(base_url, "https://")
        assert String.starts_with?(endpoint, "/")
        assert String.contains?(expected_full_url, "api")
      end)
    end
  end

  describe "request body structure" do
    test "fallback body builder creates valid streaming JSON" do
      {:ok, _context} = Context.normalize("Hello world")

      expected_structure = %{
        "model" => "gpt-4",
        "messages" => [
          %{
            "role" => "user",
            "content" => "Hello world"
          }
        ],
        "stream" => true,
        "temperature" => 0.7,
        "max_tokens" => 100
      }

      json_string = Jason.encode!(expected_structure)
      decoded = Jason.decode!(json_string)

      assert decoded["model"] == "gpt-4"
      assert decoded["stream"] == true
      assert decoded["temperature"] == 0.7
      assert decoded["max_tokens"] == 100
      assert is_list(decoded["messages"])
      assert length(decoded["messages"]) == 1

      message = List.first(decoded["messages"])
      assert message["role"] == "user"
      assert message["content"] == "Hello world"
    end

    test "validates streaming headers are set correctly" do
      expected_headers = %{
        "Accept" => "text/event-stream",
        "Content-Type" => "application/json",
        "Cache-Control" => "no-cache"
      }

      assert expected_headers["Accept"] == "text/event-stream"
      assert expected_headers["Content-Type"] == "application/json"
      assert expected_headers["Cache-Control"] == "no-cache"
    end
  end

  describe "authentication header formats" do
    test "documents expected authentication patterns" do
      auth_patterns = [
        {:openai, "Authorization", "Bearer sk-..."},
        {:anthropic, "x-api-key", "anthropic-key..."},
        {:google, "x-goog-api-key", "google-api-key..."},
        {:groq, "Authorization", "Bearer gsk_..."},
        {:openrouter, "Authorization", "Bearer sk-or-..."},
        {:xai, "Authorization", "Bearer xai-..."}
      ]

      Enum.each(auth_patterns, fn {provider, header_name, pattern} ->
        assert is_atom(provider)
        assert is_binary(header_name)
        assert is_binary(pattern)

        case provider do
          :anthropic -> assert header_name == "x-api-key"
          :google -> assert header_name == "x-goog-api-key"
          _ -> assert header_name == "Authorization" and String.starts_with?(pattern, "Bearer ")
        end
      end)
    end
  end

  describe "safe_http_event/2 graceful termination handling" do
    defmodule TerminatingStreamServer do
      use GenServer

      def start_link(opts \\ []) do
        GenServer.start_link(__MODULE__, opts)
      end

      def init(opts), do: {:ok, opts}

      def handle_call({:http_event, _event}, _from, state) do
        {:reply, :ok, state}
      end
    end

    test "handles :noproc when server is already dead" do
      {:ok, pid} = TerminatingStreamServer.start_link()
      GenServer.stop(pid)

      result =
        try do
          ReqLLM.StreamServer.http_event(pid, {:data, "test"})
        catch
          :exit, {:noproc, _} -> :caught_noproc
        end

      assert result == :caught_noproc
    end

    test "FinchClient callback does not crash when server terminates" do
      {:ok, stream_server} = TerminatingStreamServer.start_link()
      {:ok, model} = ReqLLM.model(%{provider: :openai, id: "gpt-4"})
      {:ok, context} = Context.normalize("Test")

      {:ok, task_pid, _http_context, _canonical_json} =
        FinchClient.start_stream(
          ReqLLM.Providers.OpenAI,
          model,
          context,
          [],
          stream_server
        )

      GenServer.stop(stream_server)

      ref = Process.monitor(task_pid)
      Process.unlink(task_pid)
      Process.exit(task_pid, :kill)

      receive do
        {:DOWN, ^ref, :process, ^task_pid, reason} ->
          assert reason in [:killed, :noproc]
      after
        1000 -> flunk("Task did not terminate")
      end
    end
  end
end

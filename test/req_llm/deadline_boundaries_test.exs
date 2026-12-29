defmodule ReqLLM.DeadlineBoundariesTest do
  @moduledoc """
  Characterizes which planning phases fall inside and outside each operation's
  `total_timeout` deadline today. It records current behavior, not desired behavior.

  A hook in a phase that runs in the caller waits 20 ms past the deadline. A hook in
  a phase that races the timer in another process blocks until that process is killed,
  so a phase outside the deadline would hang the test instead of passing it.
  A phase inside the deadline turns the call into a total timeout. A phase outside
  it lets the call finish, because the full budget starts after the hook returns.

  A caller phase inside the deadline uses a 20 ms deadline; one before the transport
  also proves the transport never ran. Every other call keeps a 100 ms deadline
  (300 ms for streams over local HTTP), which covers the work before a blocking hook
  or after a waiting one. When a delay in `attach_stream/4` or `translate_options/3` has
  already spent the budget, the local endpoint never answers. A completed response
  cannot then race the expired timer, and the stream must fail promptly instead of
  one deadline later.

  Generation (`generate_text`, `generate_object`) starts its deadline after model
  resolution, provider selection, option normalization and the cache lookup.
  Provider preparation, the transport, response decoding are inside it. The cache
  store runs after the response and is outside it.

  Streaming (`stream_text`) starts its deadline when the stream starts. The provider's
  `attach_stream/4` and the transport are inside it, and an expired deadline surfaces
  while the stream is consumed, not as an error from `stream_text/3`.

  Evaluation starts its deadline after provider preparation. Video submission and
  query start theirs before any planning; a video wait starts its own wait budget
  after preparation.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Error.API.Timeout
  alias ReqLLM.Response
  alias ReqLLM.StreamResponse
  alias ReqLLM.Test.ProviderRegistration
  alias ReqLLM.Test.WorkflowHTTP
  alias ReqLLM.Video
  alias ReqLLM.Video.Task, as: VideoTask

  @total_timeout 100
  @inside_timeout 20
  @stream_timeout 300
  @past 20
  @model %{provider: :deadline_probe, id: "probe-model"}
  @video_model %{provider: :minimax, id: "MiniMax-H3-custom", capabilities: %{video: true}}
  @object_schema [count: [type: :integer, required: true]]
  @questions %{urgent: %{type: :boolean}}

  defmodule Hooks do
    @moduledoc false
    @table :deadline_boundaries_hooks

    def create_table, do: :ets.new(@table, [:named_table, :public, :set])

    def configure(owner, delays) do
      :ets.delete_all_objects(@table)
      :ets.insert(@table, {:owner, owner})
      Enum.each(delays, fn {phase, ms} -> :ets.insert(@table, {{:delay, phase}, ms}) end)
    end

    def run(phase) do
      case :ets.lookup(@table, :owner) do
        [{:owner, owner}] -> send(owner, {:hook, phase})
        [] -> :ok
      end

      case :ets.lookup(@table, {:delay, phase}) do
        [{_key, :block}] -> Process.sleep(:infinity)
        [{_key, ms}] -> Process.sleep(ms)
        [] -> :ok
      end
    end
  end

  defmodule Probe do
    use ReqLLM.Provider,
      id: :deadline_probe,
      default_base_url: "https://deadline.example/v1",
      default_env_key: "DEADLINE_PROBE_API_KEY"

    def prepare_request(operation, model, input, opts) do
      Hooks.run(:prepare_request)
      super(operation, model, input, opts)
    end

    def translate_options(operation, model, opts) do
      Hooks.run(:translate_options)
      super(operation, model, opts)
    end

    def attach(request, model, opts) do
      Hooks.run(:attach)
      super(request, model, opts)
    end

    def decode_response(request_response) do
      Hooks.run(:decode_response)
      super(request_response)
    end

    def attach_stream(model, context, opts, finch_name) do
      Hooks.run(:attach_stream)
      super(model, context, opts, finch_name)
    end
  end

  defmodule VideoProvider do
    use ReqLLM.Provider, id: :minimax, default_base_url: "https://video.example"

    alias ReqLLM.Test.WorkflowHTTP
    alias ReqLLM.Video.Task, as: VideoTask

    def prepare_request(operation, _model, _input, _opts)
        when operation in [:video, :video_query] do
      Hooks.run(:prepare_request)

      {:ok,
       WorkflowHTTP.request(%Req.Response{
         status: 200,
         body: %VideoTask{task_id: "task-1", status: :succeeded, url: "https://video.example/a"}
       })}
    end
  end

  defmodule EvaluationProvider do
    use ReqLLM.Provider, id: :deadline_evaluator, default_base_url: "https://wrong.example"

    @impl ReqLLM.Provider
    def evaluation_protocols, do: ["openrouter_decisions"]

    def prepare_request(:evaluate, model, input, opts) do
      Hooks.run(:prepare_request)
      ReqLLM.Providers.CatalogGateway.prepare_request(:evaluate, model, input, opts)
    end
  end

  defmodule Router do
    @behaviour ReqLLM.Router

    defstruct []

    @impl ReqLLM.Router
    def resolve(_router, _request) do
      Hooks.run(:router)
      ReqLLM.model(%{provider: :deadline_probe, id: "probe-model"})
    end
  end

  defmodule CacheBackend do
    @behaviour ReqLLM.Cache

    @impl ReqLLM.Cache
    def generate_key(model, request, _opts), do: {model.id, request.operation}

    @impl ReqLLM.Cache
    def get(_key, _opts) do
      Hooks.run(:cache_get)
      {:error, :not_found}
    end

    @impl ReqLLM.Cache
    def put(_key, _value, _ttl, _opts) do
      Hooks.run(:cache_put)
      :ok
    end

    @impl ReqLLM.Cache
    def delete(_key, _opts), do: :ok
  end

  defmodule StreamEndpoint do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      respond(Keyword.get(opts, :mode, :finish), conn)
    end

    defp respond(:silent, conn) do
      Process.sleep(30_000)
      conn
    end

    defp respond(:finish, conn) do
      Hooks.run(:transport)

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      with {:ok, conn} <-
             Plug.Conn.chunk(
               conn,
               ~s(data: {"id":"chatcmpl-1","choices":[{"delta":{"content":"Hello"}}]}\n\n)
             ),
           {:ok, conn} <- Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
        conn
      else
        {:error, :closed} -> conn
      end
    end
  end

  setup_all do
    Hooks.create_table()
    install_evaluation_catalog()
    :ok
  end

  setup do
    Hooks.configure(self(), [])
    ProviderRegistration.register_provider(Probe)
    ProviderRegistration.register_provider(VideoProvider)
    ProviderRegistration.register_provider(EvaluationProvider)
    :ok
  end

  describe "generation deadline" do
    for operation <- [:generate_text, :generate_object] do
      @operation operation

      for {phase, boundary} <- [
            router: :outside,
            cache_get: :outside,
            prepare_request: :inside,
            translate_options: :inside,
            attach: :inside,
            transport: :inside,
            decode_response: :inside,
            cache_put: :outside
          ] do
        @phase phase
        @boundary boundary
        @timeout_before_transport boundary == :inside and
                                    phase in [:prepare_request, :translate_options, :attach]
        @raced phase in [:transport, :decode_response]
        @timeout if boundary == :inside and not @raced, do: @inside_timeout, else: @total_timeout
        @hook_delay if @raced, do: :block, else: @timeout + @past

        test "#{operation}: a delay in #{phase} longer than total_timeout is #{boundary} the deadline" do
          operation = @operation
          phase = @phase
          Hooks.configure(self(), [{phase, @hook_delay}])

          result = call(operation, phase, @timeout)

          assert_outcome(@boundary, operation, result, @timeout)
          assert_received {:hook, ^phase}

          if @timeout_before_transport do
            refute_received {:hook, :transport}
          end
        end
      end

      test "#{operation}: without delays the same call completes inside total_timeout" do
        assert_outcome(:outside, @operation, call(@operation, :none, @total_timeout), nil)
      end
    end
  end

  describe "streaming deadline" do
    for {phase, boundary} <- [router: :outside, cache_get: :outside, transport: :inside] do
      @phase phase
      @boundary boundary
      @hook_delay if phase == :transport, do: :block, else: @stream_timeout + @past

      test "stream_text: a delay in #{phase} longer than total_timeout is #{boundary} the deadline" do
        phase = @phase
        Hooks.configure(self(), [{phase, @hook_delay}])

        result = call(:stream_text, phase, @stream_timeout)

        assert_outcome(@boundary, :stream_text, result, @stream_timeout)
        assert_received {:hook, ^phase}
      end
    end

    for phase <- [:attach_stream, :translate_options] do
      @phase phase

      test "stream_text: a delay in #{phase} longer than total_timeout is inside the deadline" do
        phase = @phase
        Hooks.configure(self(), [{phase, @stream_timeout + @past}])

        {:ok, %StreamResponse{} = response} =
          with_stream_endpoint(:silent, fn redirect ->
            ReqLLM.stream_text(@model, "Hello", [
              {:on_finch_request, redirect} | options(@stream_timeout)
            ])
          end)

        returned = System.monotonic_time(:millisecond)

        assert {:stream_error, %Timeout{kind: :total, timeout: @stream_timeout}} =
                 consume(response)

        assert System.monotonic_time(:millisecond) - returned < div(@stream_timeout, 2)
        assert_received {:hook, ^phase}
      end
    end

    for phase <- [:prepare_request, :attach, :decode_response, :cache_put] do
      @phase phase

      test "stream_text never calls #{phase}, so a delay in #{phase} cannot expire the deadline" do
        phase = @phase
        Hooks.configure(self(), [{phase, @stream_timeout + @past}])

        assert_outcome(:outside, :stream_text, call(:stream_text, phase, @stream_timeout), nil)
        refute_received {:hook, ^phase}
      end
    end
  end

  describe "evaluation deadline" do
    test "starts after provider preparation, so a slow prepare_request is outside it" do
      Hooks.configure(self(), [{:prepare_request, @total_timeout + @past}])

      assert {:ok, %Response{}} = evaluate(@total_timeout, plug: &evaluation_plug/1)
      assert_received {:hook, :prepare_request}
    end

    test "covers the transport once preparation has finished" do
      Hooks.configure(self(), [{:transport, :block}])

      assert {:error, %Timeout{kind: :total, timeout: @total_timeout}} =
               evaluate(@total_timeout, plug: &evaluation_plug/1)

      assert_received {:hook, :transport}
    end
  end

  describe "video deadline" do
    test "generate_video starts its deadline before planning, so a slow prepare_request is inside it" do
      Hooks.configure(self(), [{:prepare_request, @inside_timeout + @past}])

      assert {:error, %Timeout{kind: :total, timeout: @inside_timeout}} =
               Video.generate_video(@video_model, [prompt: "A cat"],
                 total_timeout: @inside_timeout
               )

      assert_received {:hook, :prepare_request}
    end

    test "query_video starts its deadline before planning, so a slow prepare_request is inside it" do
      Hooks.configure(self(), [{:prepare_request, @inside_timeout + @past}])

      assert {:error, %Timeout{kind: :total, timeout: @inside_timeout}} =
               Video.query_video(@video_model, "task-1", total_timeout: @inside_timeout)

      assert_received {:hook, :prepare_request}
    end

    test "wait_video prepares the poll request before either the wait budget or the poll budget starts" do
      Hooks.configure(self(), [{:prepare_request, @total_timeout + @past}])

      assert {:ok, %VideoTask{status: :succeeded}} =
               Video.wait_video(@video_model, "task-1",
                 timeout: @total_timeout,
                 total_timeout: @total_timeout,
                 poll_interval: 10,
                 max_transient_retries: 0
               )

      assert_received {:hook, :prepare_request}
    end
  end

  defp install_evaluation_catalog do
    snapshot = LLMDB.Store.snapshot()
    opts = LLMDB.Store.last_opts()

    on_exit(fn ->
      if snapshot, do: LLMDB.Store.put!(snapshot, opts), else: LLMDB.Store.clear!()
    end)

    provider =
      LLMDB.Provider.new!(%{
        id: :deadline_evaluator,
        name: "deadline_evaluator",
        runtime: %{
          base_url: "https://runtime.example/v1",
          auth: %{type: "bearer", env: ["DEADLINE_EVALUATOR_TEST_KEY"]}
        }
      })

    LLMDB.Store.put!(
      LLMDB.Catalog.build([provider], [], [],
        filters: %{allow: :all, deny: %{}},
        loaded_at: nil,
        digest: "deadline-boundaries-test"
      ),
      []
    )
  end

  defp options(timeout) do
    [
      api_key: "test-key",
      total_timeout: timeout,
      cache: CacheBackend,
      max_retries: 0,
      receive_timeout: 5_000
    ]
  end

  defp call(operation, phase, timeout) do
    model = if phase == :router, do: %Router{}, else: @model
    run(operation, model, phase, options(timeout))
  end

  defp run(:generate_text, model, _phase, opts) do
    stub_transport(%{"role" => "assistant", "content" => "Hello"})
    ReqLLM.generate_text(model, "Hello", with_transport(opts))
  end

  defp run(:generate_object, model, _phase, opts) do
    stub_transport(%{
      "role" => "assistant",
      "tool_calls" => [
        %{
          "id" => "call-1",
          "type" => "function",
          "function" => %{"name" => "structured_output", "arguments" => ~s({"count":42})}
        }
      ]
    })

    ReqLLM.generate_object(model, "Hello", @object_schema, with_transport(opts))
  end

  defp run(:stream_text, model, _phase, opts) do
    with_stream_endpoint(:finish, fn redirect ->
      ReqLLM.stream_text(model, "Hello", [{:on_finch_request, redirect} | opts])
      |> eager()
    end)
  end

  defp stub_transport(message) do
    Req.Test.stub(__MODULE__, fn conn ->
      Hooks.run(:transport)

      Req.Test.json(conn, %{
        "id" => "deadline-probe",
        "model" => "probe-model",
        "choices" => [%{"message" => message, "finish_reason" => "stop"}],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      })
    end)
  end

  defp with_transport(opts) do
    Keyword.put(opts, :req_http_options, plug: {Req.Test, __MODULE__})
  end

  defp with_stream_endpoint(mode, fun) do
    server =
      start_supervised!(
        {Bandit,
         plug: {StreamEndpoint, mode: mode},
         port: 0,
         ip: {127, 0, 0, 1},
         thousand_island_options: [shutdown_timeout: 100]},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)
    fun.(fn request -> %{request | scheme: :http, host: "127.0.0.1", port: port} end)
  end

  defp eager({:ok, %StreamResponse{} = response}), do: {:ok, {:consumed, consume(response)}}
  defp eager(other), do: other

  defp consume(%StreamResponse{} = response) do
    {:ok, StreamResponse.text(response)}
  rescue
    error in ReqLLM.Error.API.Stream -> {:stream_error, error.cause}
  end

  defp assert_outcome(:inside, operation, result, timeout) when operation != :stream_text do
    assert {:error, %Timeout{kind: :total, timeout: ^timeout}} = result
  end

  defp assert_outcome(:inside, :stream_text, result, timeout) do
    assert {:ok, {:consumed, {:stream_error, %Timeout{kind: :total, timeout: ^timeout}}}} =
             result
  end

  defp assert_outcome(:outside, :generate_text, result, _timeout) do
    assert {:ok, %Response{} = response} = result
    assert Response.text(response) == "Hello"
  end

  defp assert_outcome(:outside, :generate_object, result, _timeout) do
    assert {:ok, %Response{} = response} = result
    assert Response.object(response) == %{"count" => 42}
  end

  defp assert_outcome(:outside, :stream_text, result, _timeout) do
    assert {:ok, {:consumed, {:ok, "Hello"}}} = result
  end

  defp evaluate(timeout, http_options) do
    model = %LLMDB.Model{
      provider: :deadline_evaluator,
      id: "evaluator",
      model: "evaluator",
      provider_model_id: "wrong-model",
      base_url: "https://wrong-model.example",
      capabilities: %{evaluate: true, chat: false},
      execution: %{
        evaluate: %{
          supported: true,
          family: "openrouter_decisions",
          wire_protocol: "openrouter_decisions",
          base_url: "https://gateway.example/v1",
          path: "/v1/custom/decide",
          provider_model_id: "wire-evaluator"
        }
      },
      catalog_only: false
    }

    ReqLLM.evaluate(model, "refund", @questions,
      api_key: "key",
      total_timeout: timeout,
      max_retries: 0,
      req_http_options: http_options
    )
  end

  defp evaluation_plug(conn) do
    Hooks.run(:transport)

    Req.Test.json(conn, %{
      "model" => "wire-evaluator",
      "answers" => %{"urgent" => %{"type" => "noul", "noul" => 0.7}},
      "usage" => %{"input_tokens" => 8, "output_tokens" => 3}
    })
  end
end

defmodule ReqLLM.Providers.AnthropicPlannedRequestTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime

  defmodule DelegatingAnthropic do
    def prepare_request(operation, model, input, opts),
      do: ReqLLM.Providers.Anthropic.prepare_request(operation, model, input, opts)
  end

  defmodule OverrideAnthropic do
    use ReqLLM.Provider,
      id: :anthropic,
      default_base_url: "https://override.example",
      default_env_key: "OVERRIDE_ANTHROPIC_KEY"

    def prepare_planned_request(_plan, _input), do: raise("planned path reached the override")

    def prepare_request(operation, model, input, opts) do
      send(self(), {:override_prepared, operation, model.id, input, opts})
      {:error, :override_v1}
    end
  end

  setup do
    {:ok, context} = ReqLLM.Context.normalize("Hello")

    models =
      LLMDB.models(:anthropic) ++
        Enum.map(LLMDB.models(:anthropic), &ReqLLM.model!/1) ++
        [ReqLLM.model!(%{provider: :anthropic, id: "planned-claude"})]

    %{context: context, models: models}
  end

  test "prepares the same request and legacy plan metadata as the v1 callback", %{
    context: context,
    models: models
  } do
    for model <- models,
        opts <- [
          [api_key: "test-key", max_tokens: 64],
          [api_key: "test-key", stream: true],
          [api_key: "test-key", stream?: true],
          [temperature: 0.2, system_prompt: "Be brief", max_tokens: 64, api_key: "test-key"],
          [api_key: "test-key", provider_options: [thinking: %{type: "enabled"}]],
          [api_key: "test-key", req_http_options: [headers: [{"x-custom", "1"}]]]
        ] do
      assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, Anthropic, opts, :req)
      assert {:ok, planned} = Runtime.prepare(plan, context)
      assert {:ok, v1} = Anthropic.prepare_request(:chat, model, context, opts)

      assert comparable(planned) == comparable(v1)
      refute Enum.any?(Map.values(planned.options), &match?(%RequestPlan{}, &1))
    end
  end

  test "prepares the same request as the v1 callback under inherited Req defaults", %{
    context: context,
    models: [model | _]
  } do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    Req.default_options(Keyword.put(defaults, :auth, {:bearer, "inherited-credential"}))
    opts = [api_key: "test-key", max_tokens: 64]

    assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, Anthropic, opts, :req)
    assert {:ok, planned} = Runtime.prepare(plan, context)
    assert {:ok, v1} = Anthropic.prepare_request(:chat, model, context, opts)

    assert planned.options[:auth] == {:bearer, "inherited-credential"}
    assert comparable(planned) == comparable(v1)
  end

  test "keeps the v1 callback when options name a different operation", %{
    context: context,
    models: [model | _]
  } do
    for operation <- [:embedding, :object, nil] do
      opts = [api_key: "test-key", operation: operation]

      assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, Anthropic, opts, :req)

      assert comparable_result(Runtime.prepare(plan, context)) ==
               comparable_result(Anthropic.prepare_request(:chat, model, context, opts))
    end
  end

  test "keeps the v1 callback for a delegating wrapper", %{
    context: context,
    models: [model | _]
  } do
    opts = [api_key: "test-key", max_tokens: 64]

    assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, DelegatingAnthropic, opts, :req)
    assert {:ok, delegated} = Runtime.prepare(plan, context)
    assert {:ok, v1} = Anthropic.prepare_request(:chat, model, context, opts)

    assert comparable(delegated) == comparable(v1)
  end

  test "generate_text hands its plan to Anthropic without building a second plan" do
    Req.Test.stub(__MODULE__, &stub_message/1)

    calls =
      traced_calls(
        [
          {RequestPlan, :build, 3},
          {RequestPlan, :build_resolved, 3},
          {Anthropic, :prepare_planned_request, 2},
          {Anthropic, :prepare_request, 4}
        ],
        fn ->
          assert {:ok, response} =
                   ReqLLM.generate_text("anthropic:claude-sonnet-4-5", "Hello",
                     api_key: "test-key",
                     req_http_options: [plug: {Req.Test, __MODULE__}]
                   )

          assert ReqLLM.Response.text(response) == "Hi there"
        end
      )

    assert [[%RequestPlan{operation: :chat, provider_module: Anthropic}, _input]] =
             calls_to(calls, Anthropic, :prepare_planned_request)

    assert calls_to(calls, Anthropic, :prepare_request) == []
    assert calls_to(calls, RequestPlan, :build) == []
    assert [[_plan, _model, _opts]] = calls_to(calls, RequestPlan, :build_resolved)
    assert_received {:wire, %{"messages" => [%{"role" => "user"}]}}
  end

  describe "a provider registered as :anthropic" do
    setup do
      on_exit(fn -> ReqLLM.Providers.register(Anthropic) end)
      {:ok, :anthropic} = ReqLLM.Providers.register(OverrideAnthropic)
      :ok
    end

    test "receives the v1 callback from generate_text" do
      assert {:error, :override_v1} =
               ReqLLM.generate_text("anthropic:claude-sonnet-4-5", "Hello", api_key: "test-key")

      assert_received {:override_prepared, :chat, model_id, _input, opts}
      assert model_id =~ "claude-sonnet-4-5"
      assert opts[:api_key] == "test-key"
    end

    test "is rejected the same way on both paths after the plan was built", %{
      context: context,
      models: [model | _]
    } do
      opts = [api_key: "test-key"]

      ReqLLM.Providers.register(Anthropic)
      assert {:ok, plan} = RequestPlan.from_resolved(model, :chat, Anthropic, opts, :req)
      {:ok, :anthropic} = ReqLLM.Providers.register(OverrideAnthropic)

      planned = comparable_result(Runtime.prepare(plan, context))
      v1 = comparable_result(Anthropic.prepare_request(:chat, model, context, opts))

      assert planned == v1
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} = planned
    end
  end

  defp stub_message(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    send(self(), {:wire, Jason.decode!(raw)})

    Req.Test.json(conn, %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-sonnet-4-5",
      "content" => [%{"type" => "text", "text" => "Hi there"}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 5, "output_tokens" => 3}
    })
  end

  defp traced_calls(mfas, fun) do
    tracer = spawn_link(fn -> collect_calls([]) end)
    Enum.each(mfas, &:erlang.trace_pattern(&1, true, [:local]))
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      fun.()
      ref = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _pid, ^ref} -> :ok
      end

      send(tracer, {:dump, self()})

      receive do
        {:calls, calls} -> calls
      end
    after
      :erlang.trace(self(), false, [:call])
      Enum.each(mfas, &:erlang.trace_pattern(&1, false, [:local]))
    end
  end

  defp calls_to(calls, module, function) do
    for {^module, ^function, args} <- calls, do: args
  end

  defp collect_calls(acc) do
    receive do
      {:trace, _pid, :call, {module, function, args}} ->
        collect_calls([{module, function, args} | acc])

      {:dump, from} ->
        send(from, {:calls, Enum.reverse(acc)})
    end
  end

  defp comparable(%Req.Request{} = request) do
    private =
      request.private
      |> Map.delete(:req_llm_request_id)
      |> Map.update!(:req_llm_telemetry, &Map.delete(&1, :request_id))

    json = Anthropic.encode_body(request).options[:json]
    refute is_nil(json)

    {request.url, request.method, request.headers, request.options, private,
     Keyword.keys(request.request_steps), Keyword.keys(request.response_steps), json}
  end

  defp comparable_result({:ok, %Req.Request{} = request}), do: {:ok, comparable(request)}

  defp comparable_result({:error, %{stacktrace: _} = error}),
    do: {:error, %{error | stacktrace: nil}}

  defp comparable_result(result), do: result
end

defmodule ReqLLM.Providers.AnthropicPlannedObjectRequestTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime

  @schema [
    name: [type: :string, required: true, doc: "Name"],
    age: [type: :pos_integer, doc: "Age"]
  ]
  @model_id "anthropic:claude-sonnet-4-5"

  defmodule DelegatingAnthropic do
    def prepare_request(operation, model, input, opts),
      do: ReqLLM.Providers.Anthropic.prepare_request(operation, model, input, opts)
  end

  defmodule LookalikeAnthropic do
    def prepare_planned_request(_plan, _input), do: raise("planned path reached the lookalike")

    def prepare_request(operation, model, input, opts) do
      send(self(), {:lookalike_prepared, operation, model.id, input, opts})
      {:error, :lookalike_v1}
    end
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
    {:ok, compiled} = ReqLLM.Schema.compile(@schema)

    tool =
      ReqLLM.Tool.new!(
        name: "other",
        description: "Another tool",
        parameter_schema: [x: [type: :string]],
        callback: fn _args -> {:ok, "done"} end
      )

    models =
      LLMDB.models(:anthropic) ++
        Enum.map(LLMDB.models(:anthropic), &ReqLLM.model!/1) ++
        [ReqLLM.model!(%{provider: :anthropic, id: "planned-claude"})]

    %{compiled: compiled, tool: tool, models: models}
  end

  test "prepares the same request and legacy plan metadata as the v1 callback", %{
    compiled: compiled,
    tool: tool,
    models: models
  } do
    option_sets = [
      [api_key: "test-key", max_tokens: 64],
      [api_key: "test-key", stream: true],
      [api_key: "test-key", stream?: true],
      [max_tokens: 64, temperature: 0.2, system_prompt: "Be brief", api_key: "test-key"],
      [api_key: "test-key", provider_options: [thinking: %{type: "enabled"}]],
      [api_key: "test-key", req_http_options: [headers: [{"x-custom", "1"}]]],
      [api_key: "test-key", tools: [tool]],
      [api_key: "test-key", anthropic_structured_output_mode: :tool_strict],
      [api_key: "test-key", anthropic_structured_output_mode: :json_schema, tools: [tool]],
      [api_key: "test-key", operation: :embedding],
      [api_key: "test-key", operation: nil]
    ]

    for model <- models, opts <- option_sets do
      opts = Keyword.put(opts, :compiled_schema, compiled)

      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, Anthropic, opts, :req)
      assert {:ok, planned} = Runtime.prepare(plan, "Generate a person")
      assert {:ok, v1} = Anthropic.prepare_request(:object, model, "Generate a person", opts)

      assert comparable(planned) == comparable(v1)
      refute Enum.any?(Map.values(planned.options), &match?(%RequestPlan{}, &1))
    end
  end

  test "prepares both structured output modes", %{compiled: compiled, tool: tool} do
    base = [api_key: "test-key", compiled_schema: compiled]

    {:ok, json_mode} = prepare_planned(base)
    {:ok, tool_mode} = prepare_planned(Keyword.put(base, :tools, [tool]))

    json_body = Anthropic.encode_body(json_mode).options[:json]
    tool_body = Anthropic.encode_body(tool_mode).options[:json]

    assert json_body[:output_config][:format][:type] == "json_schema"
    assert Enum.any?(tool_body[:tools], &(&1[:name] == "structured_output"))
  end

  test "prepares the same request as the v1 callback under inherited Req defaults", %{
    compiled: compiled,
    models: [model | _]
  } do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    Req.default_options(Keyword.put(defaults, :auth, {:bearer, "inherited-credential"}))
    opts = [api_key: "test-key", max_tokens: 64, compiled_schema: compiled]

    assert {:ok, plan} = RequestPlan.from_resolved(model, :object, Anthropic, opts, :req)
    assert {:ok, planned} = Runtime.prepare(plan, "Generate a person")
    assert {:ok, v1} = Anthropic.prepare_request(:object, model, "Generate a person", opts)

    assert planned.options[:auth] == {:bearer, "inherited-credential"}
    assert comparable(planned) == comparable(v1)
  end

  test "returns the same errors and raises as the v1 callback", %{
    compiled: compiled,
    tool: tool,
    models: [model | _]
  } do
    base = %LLMDB.Model{provider: :anthropic, id: "claude-sonnet-4-5"}
    opts = [api_key: "test-key", compiled_schema: compiled]
    assistant_last = [%{role: "user", content: "Hi"}, %{role: "assistant", content: "Hello"}]

    cases = [
      {model, assistant_last, opts},
      {model, "Hi", Keyword.delete(opts, :compiled_schema)},
      {model, "Hi", Keyword.put(opts, :stream, :oops)},
      {model, "Hi", Keyword.put(opts, :stream_transport, :bogus)},
      {model, "Hi", Keyword.put(opts, :tools, [tool, tool])},
      {%{base | catalog_only: true}, "Hi", opts},
      {%{base | execution: %{object: %{supported: false}}}, "Hi", opts},
      {%{base | extra: %{wire: %{protocol: "openai_chat"}}}, "Hi", opts},
      {%{base | extra: %{wire: %{protocol: 123}}}, "Hi", opts}
    ]

    for {model, prompt, opts} <- cases do
      planned =
        outcome(fn ->
          with {:ok, plan} <- RequestPlan.from_resolved(model, :object, Anthropic, opts, :req) do
            Runtime.prepare(plan, prompt)
          end
        end)

      v1 = outcome(fn -> Anthropic.prepare_request(:object, model, prompt, opts) end)

      assert planned == v1
    end
  end

  test "rejects unsupported models with the plan validation errors", %{compiled: compiled} do
    base = %LLMDB.Model{provider: :anthropic, id: "claude-sonnet-4-5"}
    opts = [api_key: "test-key", compiled_schema: compiled]

    for {model, message} <- [
          {%{base | catalog_only: true}, "the model is catalog-only"},
          {%{base | execution: %{object: %{supported: false}}},
           "the model does not support :object"}
        ] do
      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, Anthropic, opts, :req)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^message}} =
               Runtime.prepare(plan, "Generate a person")
    end
  end

  test "builds one confirmed plan and no second plan for buffered generate_object" do
    Req.Test.stub(__MODULE__, &stub_message/1)

    calls =
      traced_calls(
        [
          {RequestPlan, :build, 3},
          {RequestPlan, :build_resolved, 3},
          {ReqLLM.ModelResolution, :resolve, 1},
          {ReqLLM.Provider.Options, :normalize_flat_provider_options, 2},
          {ReqLLM.Provider.Options, :process, 4}
        ],
        fn ->
          assert {:ok, response} =
                   ReqLLM.generate_object(@model_id, "Generate a person", @schema,
                     api_key: "test-key",
                     req_http_options: [plug: {Req.Test, __MODULE__}]
                   )

          assert response.object == %{"name" => "Alice", "age" => 30}
        end
      )

    assert calls_to(calls, RequestPlan, :build) == []
    assert calls_to(calls, ReqLLM.ModelResolution, :resolve) |> length() == 3

    assert calls_to(calls, ReqLLM.Provider.Options, :normalize_flat_provider_options) |> length() ==
             2

    assert [[_plan, _model, confirmed_opts]] = calls_to(calls, RequestPlan, :build_resolved)

    assert [[_provider, :chat, _model, processed_opts]] =
             calls_to(calls, ReqLLM.Provider.Options, :process)

    assert confirmed_opts == Keyword.delete(processed_opts, :context)
    assert confirmed_opts[:operation] == :object
    assert get_in(confirmed_opts, [:provider_options, :output_format, :type]) == "json_schema"
  end

  test "generates objects through the planned path in both structured output modes", %{tool: tool} do
    Req.Test.stub(__MODULE__, &stub_message/1)

    for {extra, mode} <- [{[], :json_schema}, {[tools: [tool]], :tool_strict}] do
      assert {:ok, response} =
               ReqLLM.generate_object(
                 @model_id,
                 "Generate a person",
                 @schema,
                 [
                   api_key: "test-key",
                   req_http_options: [plug: {Req.Test, __MODULE__}, headers: [{"x-test", "1"}]]
                 ] ++ extra
               )

      assert response.object == %{"name" => "Alice", "age" => 30}
      assert_received {:wire, body}
      assert body["model"] =~ "claude-sonnet-4-5"
      assert is_map(body["output_config"]) == (mode == :json_schema)

      assert Enum.any?(body["tools"] || [], &(&1["name"] == "structured_output")) ==
               (mode == :tool_strict)
    end
  end

  describe "providers outside the allowlist" do
    test "a delegating wrapper keeps the v1 callback", %{compiled: compiled, models: [model | _]} do
      opts = [api_key: "test-key", compiled_schema: compiled]

      assert {:ok, plan} =
               RequestPlan.from_resolved(model, :object, DelegatingAnthropic, opts, :req)

      {delegated, calls} =
        traced_calls_with_result(
          [{RequestPlan, :build, 3}, {RequestPlan, :build_resolved, 3}],
          fn -> Runtime.prepare(plan, "Generate a person") end
        )

      assert {:ok, v1} = Anthropic.prepare_request(:object, model, "Generate a person", opts)
      assert {:ok, delegated} = delegated
      assert comparable(delegated) == comparable(v1)
      assert length(calls_to(calls, RequestPlan, :build)) == 1
      assert calls_to(calls, RequestPlan, :build_resolved) == []
    end

    test "a lookalike module exporting prepare_planned_request/2 keeps the v1 callback", %{
      compiled: compiled,
      models: [model | _]
    } do
      opts = [api_key: "test-key", compiled_schema: compiled]

      assert {:ok, plan} =
               RequestPlan.from_resolved(model, :object, LookalikeAnthropic, opts, :req)

      assert {:error, :lookalike_v1} = Runtime.prepare(plan, "Generate a person")
      assert_received {:lookalike_prepared, :object, _model_id, "Generate a person", ^opts}
    end
  end

  describe "a provider registered as :anthropic" do
    setup do
      on_exit(fn -> ReqLLM.Providers.register(Anthropic) end)
      {:ok, :anthropic} = ReqLLM.Providers.register(OverrideAnthropic)
      :ok
    end

    test "receives the v1 callback from generate_object" do
      assert {:error, :override_v1} =
               ReqLLM.generate_object(@model_id, "Generate a person", @schema,
                 api_key: "test-key"
               )

      assert_received {:override_prepared, :object, model_id, %ReqLLM.Context{}, opts}
      assert model_id =~ "claude-sonnet-4-5"
      assert opts[:api_key] == "test-key"
      assert %{schema: @schema} = opts[:compiled_schema]
    end

    test "is rejected the same way on both paths after the plan was built", %{
      compiled: compiled,
      models: [model | _]
    } do
      opts = [api_key: "test-key", compiled_schema: compiled]

      ReqLLM.Providers.register(Anthropic)
      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, Anthropic, opts, :req)
      {:ok, :anthropic} = ReqLLM.Providers.register(OverrideAnthropic)

      planned = outcome(fn -> Runtime.prepare(plan, "Generate a person") end)
      v1 = outcome(fn -> Anthropic.prepare_request(:object, model, "Generate a person", opts) end)

      assert planned == v1
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} = planned
    end
  end

  defp prepare_planned(opts) do
    {:ok, model} = ReqLLM.model(@model_id)
    {:ok, plan} = RequestPlan.from_resolved(model, :object, Anthropic, opts, :req)
    Runtime.prepare(plan, "Generate a person")
  end

  defp stub_message(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = Jason.decode!(raw)
    send(self(), {:wire, body})
    tool? = Enum.any?(body["tools"] || [], &(&1["name"] == "structured_output"))
    payload = %{"name" => "Alice", "age" => 30}

    content =
      if tool? do
        [
          %{
            "type" => "tool_use",
            "id" => "tu_1",
            "name" => "structured_output",
            "input" => payload
          }
        ]
      else
        [%{"type" => "text", "text" => Jason.encode!(payload)}]
      end

    Req.Test.json(conn, %{
      "id" => "msg_1",
      "type" => "message",
      "role" => "assistant",
      "model" => body["model"],
      "content" => content,
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7}
    })
  end

  defp traced_calls(mfas, fun), do: elem(traced_calls_with_result(mfas, fun), 1)

  defp traced_calls_with_result(mfas, fun) do
    tracer = spawn_link(fn -> collect_calls([]) end)
    Enum.each(mfas, &:erlang.trace_pattern(&1, true, [:local]))
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      result = fun.()
      ref = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _pid, ^ref} -> :ok
      end

      send(tracer, {:dump, self()})

      receive do
        {:calls, calls} -> {result, calls}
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

  defp outcome(fun) do
    comparable_result(fun.())
  rescue
    exception -> {:raised, exception.__struct__, Exception.message(exception)}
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

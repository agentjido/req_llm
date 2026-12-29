defmodule ReqLLM.Providers.OpenAIPlannedObjectRequestTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime
  alias ReqLLM.Test.CallTrace

  @schema [
    name: [type: :string, required: true, doc: "Name"],
    age: [type: :pos_integer, doc: "Age"]
  ]
  @chat_model "openai:gpt-4-0125-preview"
  @responses_model "openai:gpt-5"
  @metadata_keys [
    :api_module,
    :operation,
    :provider,
    :provider_module,
    :surface,
    :transport,
    :warnings
  ]

  defmodule DelegatingOpenAI do
    def prepare_request(operation, model, input, opts),
      do: ReqLLM.Providers.OpenAI.prepare_request(operation, model, input, opts)
  end

  defmodule LookalikeOpenAI do
    def prepare_planned_request(_plan, _input), do: raise("planned path reached the lookalike")

    def prepare_request(operation, model, input, opts) do
      send(self(), {:lookalike_prepared, operation, model.id, input, opts})
      {:error, :lookalike_v1}
    end
  end

  defmodule OverrideOpenAI do
    use ReqLLM.Provider,
      id: :openai,
      default_base_url: "https://override.example",
      default_env_key: "OVERRIDE_OPENAI_KEY"

    def prepare_planned_request(_plan, _input), do: raise("planned path reached the override")

    def prepare_request(operation, model, input, opts) do
      send(self(), {:override_prepared, operation, model.id, input, opts})
      {:error, :override_v1}
    end
  end

  defmodule ExternalProvider do
    use ReqLLM.Provider,
      id: :planned_object_external,
      default_base_url: "https://external.example/v1",
      default_env_key: "PLANNED_OBJECT_EXTERNAL_KEY"

    def prepare_planned_request(_plan, _input), do: raise("planned path reached the external")

    @impl ReqLLM.Provider
    def prepare_request(operation, model, input, opts) do
      send(self(), {:external, :prepare_request, operation, model.id})
      ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model, input, opts)
    end

    @impl ReqLLM.Provider
    def translate_options(operation, _model, opts) do
      send(self(), {:external, :translate_options, operation})
      {opts, []}
    end

    @impl ReqLLM.Provider
    def attach(request, model, opts) do
      send(self(), {:external, :attach, model.id})
      ReqLLM.Provider.Defaults.default_attach(__MODULE__, request, model, opts)
    end
  end

  defmodule FixedRouter do
    @behaviour ReqLLM.Router

    defstruct [:model]

    @impl true
    def resolve(%__MODULE__{model: model}, _request), do: {:ok, model}
  end

  setup do
    fixtures()
  end

  @doc false
  def fixtures do
    {:ok, compiled} = ReqLLM.Schema.compile(@schema)

    tool =
      ReqLLM.Tool.new!(
        name: "other",
        description: "Another tool",
        parameter_schema: [x: [type: :string]],
        callback: fn _args -> {:ok, "done"} end
      )

    base = %LLMDB.Model{provider: :openai, id: "gpt-4o", model: "gpt-4o"}

    models =
      LLMDB.models(:openai) ++
        Enum.map(
          Enum.filter(LLMDB.models(:openai), &(&1.id in ~w(gpt-4o gpt-5 gpt-5-2025-08-07))),
          &ReqLLM.model!/1
        ) ++
        [
          ReqLLM.model!(%{
            provider: :openai,
            id: "planned-chat",
            extra: %{wire: %{protocol: "openai_chat"}}
          }),
          ReqLLM.model!(%{
            provider: :openai,
            id: "planned-resp",
            extra: %{wire: %{protocol: "openai_responses"}}
          }),
          %{base | id: "", model: "gpt-4o"},
          %{base | id: "", model: "gpt-5"},
          %{base | id: "", model: "gpt-5-codex"},
          %{base | id: "gpt-5", model: "gpt-5"},
          %{base | provider_model_id: "ft:gpt-4o:org::abc"}
        ]

    %{compiled: compiled, tool: tool, models: models, base: base}
  end

  test "direct string callbacks attach the enriched model for usage and telemetry", %{
    compiled: compiled
  } do
    for spec <- ["openai:gpt-4o-mini", "openai:gpt-5"],
        {operation, opts} <- [chat: [], object: [compiled_schema: compiled]] do
      first = ReqLLM.model!(spec)
      expected = ReqLLM.model!(first)

      assert {:ok, request} =
               OpenAI.prepare_request(operation, spec, "Hello", [api_key: "test-key"] ++ opts)

      assert request.private.req_llm_model.provider_model_id == expected.provider_model_id
      assert request.private.req_llm_model == expected
    end
  end

  test "prepares both structured output modes on both OpenAI surfaces", %{compiled: compiled} do
    base = [api_key: "test-key", compiled_schema: compiled]

    for {spec, path, schema_in} <- [
          {@chat_model, "/chat/completions", [:response_format, :json_schema]},
          {@responses_model, "/responses", [:text, :format]}
        ] do
      {:ok, model} = ReqLLM.model(spec)
      {:ok, json_mode} = planned(model, [openai_structured_output_mode: :json_schema] ++ base)
      {:ok, tool_mode} = planned(model, [openai_structured_output_mode: :tool_strict] ++ base)

      assert json_mode.url.path == path
      assert tool_mode.url.path == path
      assert json_mode.private.req_llm_request_plan.api_module == api_module(path)

      json_body = wire_body(json_mode)
      tool_body = wire_body(tool_mode)

      refute is_nil(get_in(json_body, schema_in))
      assert inspect(tool_body) =~ "structured_output"
      refute inspect(json_body) =~ "structured_output"
    end
  end

  test "prepares the same request as the v1 callback under inherited Req defaults", %{
    compiled: compiled,
    models: [model | _]
  } do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    Req.default_options(Keyword.put(defaults, :connect_options, timeout: 12_345))
    opts = [api_key: "test-key", max_tokens: 64, compiled_schema: compiled]

    assert {:ok, planned} = planned(model, opts)
    assert {:ok, v1} = OpenAI.prepare_request(:object, model, "Generate a person", opts)

    assert planned.options[:connect_options] == [timeout: 12_345]
    assert comparable(planned) == comparable(v1)
  end

  test "keeps the legacy metadata map and never exposes the plan", %{
    compiled: compiled,
    models: [model | _]
  } do
    opts = [api_key: "test-key", compiled_schema: compiled, stream: true]

    assert {:ok, request} = planned(model, opts)
    metadata = request.private.req_llm_request_plan

    assert metadata |> Map.keys() |> Enum.sort() == @metadata_keys
    refute match?(%RequestPlan{}, metadata)
    refute Enum.any?(Map.values(request.options), &match?(%RequestPlan{}, &1))
    refute Enum.any?(Map.values(request.private), &match?(%RequestPlan{}, &1))
  end

  test "returns the same errors and raises as the v1 callback", %{
    compiled: compiled,
    tool: tool,
    base: base
  } do
    opts = [api_key: "test-key", compiled_schema: compiled]
    chat = %{base | extra: %{wire: %{protocol: "openai_chat"}}}
    pdf = ReqLLM.Message.ContentPart.file("zip", "a.zip", "application/zip")
    zip_context = ReqLLM.Context.new([ReqLLM.Context.user([pdf])])

    cases = [
      {base, "Hi", Keyword.delete(opts, :compiled_schema)},
      {base, "Hi", Keyword.put(opts, :stream, :oops)},
      {base, "Hi", Keyword.put(opts, :stream_transport, :bogus)},
      {chat, "Hi", Keyword.put(opts, :provider_options, openai_stream_transport: :websocket)},
      {chat, "Hi", Keyword.put(opts, :stream, true)},
      {base, "Hi", Keyword.put(opts, :tools, [tool, tool])},
      {base, 42, opts},
      {base, zip_context, opts},
      {%{base | extra: %{wire: %{protocol: "openai_responses"}}}, zip_context, opts},
      {%{base | catalog_only: true}, "Hi", opts},
      {%{base | execution: %{object: %{supported: false}}}, "Hi", opts},
      {%LLMDB.Model{provider: :openai, id: nil, model: nil}, "Hi", opts}
    ]

    for {model, prompt, opts} <- cases do
      planned =
        outcome(fn ->
          with {:ok, plan} <- RequestPlan.from_resolved(model, :object, OpenAI, opts, :req) do
            Runtime.prepare(plan, prompt)
          end
        end)

      v1 = outcome(fn -> OpenAI.prepare_request(:object, model, prompt, opts) end)

      assert planned == v1
    end
  end

  test "rejects unsupported models with the plan validation errors", %{
    compiled: compiled,
    base: base
  } do
    opts = [api_key: "test-key", compiled_schema: compiled]

    for {model, message} <- [
          {%{base | catalog_only: true}, "the model is catalog-only"},
          {%{base | execution: %{object: %{supported: false}}},
           "the model does not support :object"}
        ] do
      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, OpenAI, opts, :req)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^message}} =
               Runtime.prepare(plan, "Generate a person")
    end
  end

  test "keeps a router model with an empty id on the same request as the v1 callback", %{
    compiled: compiled,
    base: base
  } do
    opts = [api_key: "test-key", compiled_schema: compiled]

    for model <- [
          %{base | id: "", model: "gpt-4o"},
          %{base | id: "", model: "gpt-5"},
          %{base | id: "", model: "gpt-5-codex"},
          %{base | id: "", model: "o3-pro"},
          %{base | id: "", model: "gpt-5", extra: %{wire: %{protocol: "openai_responses"}}},
          %{base | id: "", model: "gpt-4o", provider_model_id: "gpt-5-codex"}
        ] do
      assert {:ok, planned} = planned(model, opts)
      assert {:ok, v1} = OpenAI.prepare_request(:object, model, "Generate a person", opts)

      assert comparable(planned) == comparable(v1)
    end
  end

  test "generates objects for a router model with an empty id" do
    Req.Test.stub(__MODULE__, &stub_message/1)

    for model <- [
          %LLMDB.Model{provider: :openai, id: "", model: "gpt-4o"},
          %LLMDB.Model{provider: :openai, id: "", model: "gpt-5"}
        ] do
      assert {:ok, response} =
               ReqLLM.generate_object(
                 %FixedRouter{model: model},
                 "Generate a person",
                 @schema,
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert response.object == %{"name" => "Alice", "age" => 30}
      assert_received {:wire, "/chat/completions", _body}
    end
  end

  test "builds one confirmed plan and no second plan for buffered generate_object" do
    Req.Test.stub(__MODULE__, &stub_message/1)

    for spec <- [@chat_model, @responses_model], mode <- [:json_schema, :tool_strict] do
      calls =
        traced_calls(
          [
            {RequestPlan, :build, 3},
            {RequestPlan, :build_resolved, 3},
            {ReqLLM.ModelResolution, :resolve, 1},
            {ReqLLM.Provider.Options.Precedence, :normalize_flat, 3},
            {ReqLLM.Provider.Options, :process, 4}
          ],
          fn ->
            assert {:ok, response} =
                     ReqLLM.generate_object(spec, "Generate a person", @schema,
                       api_key: "test-key",
                       openai_structured_output_mode: mode,
                       req_http_options: [plug: {Req.Test, __MODULE__}]
                     )

            assert response.object == %{"name" => "Alice", "age" => 30}
          end
        )

      assert calls_to(calls, RequestPlan, :build) == []
      assert [[_spec], [%LLMDB.Model{}]] = calls_to(calls, ReqLLM.ModelResolution, :resolve)

      assert calls_to(calls, ReqLLM.Provider.Options.Precedence, :normalize_flat)
             |> length() == 2

      assert [[_plan, _model, confirmed_opts]] = calls_to(calls, RequestPlan, :build_resolved)

      assert [[_provider, :chat, _model, processed_opts]] =
               calls_to(calls, ReqLLM.Provider.Options, :process)

      assert confirmed_opts == Keyword.delete(processed_opts, :context)
      assert confirmed_opts[:operation] == :object

      case mode do
        :json_schema ->
          assert get_in(confirmed_opts, [:provider_options, :response_format, :type]) ==
                   "json_schema"

        :tool_strict ->
          assert [%{name: "structured_output"}] =
                   Enum.map(confirmed_opts[:tools], &Map.take(&1, [:name]))
      end
    end
  end

  test "generates objects through the planned path on both surfaces and output modes" do
    Req.Test.stub(__MODULE__, &stub_message/1)

    for {spec, path} <- [{@chat_model, "/chat/completions"}, {@responses_model, "/responses"}],
        mode <- [:json_schema, :tool_strict] do
      assert {:ok, response} =
               ReqLLM.generate_object(spec, "Generate a person", @schema,
                 api_key: "test-key",
                 openai_structured_output_mode: mode,
                 req_http_options: [plug: {Req.Test, __MODULE__}, headers: [{"x-test", "1"}]]
               )

      assert response.object == %{"name" => "Alice", "age" => 30}
      assert_received {:wire, ^path, body}
      assert inspect(body["tools"]) =~ "structured_output" == (mode == :tool_strict)
    end
  end

  describe "providers outside the allowlist" do
    test "a delegating wrapper keeps the v1 callback", %{compiled: compiled, models: models} do
      model = Enum.find(models, &(&1.id == "gpt-4o"))
      opts = [api_key: "test-key", compiled_schema: compiled]

      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, DelegatingOpenAI, opts, :req)

      {delegated, calls} =
        traced_calls_with_result(
          [{RequestPlan, :build, 3}, {RequestPlan, :build_resolved, 3}],
          fn -> Runtime.prepare(plan, "Generate a person") end
        )

      assert {:ok, v1} = OpenAI.prepare_request(:object, model, "Generate a person", opts)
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

      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, LookalikeOpenAI, opts, :req)

      assert {:error, :lookalike_v1} = Runtime.prepare(plan, "Generate a person")
      assert_received {:lookalike_prepared, :object, _model_id, "Generate a person", ^opts}
    end

    test "an external provider keeps the v1 callback and sees :chat in translate_options" do
      {:ok, :planned_object_external} = ReqLLM.Providers.register(ExternalProvider)
      on_exit(fn -> ReqLLM.Providers.unregister(:planned_object_external) end)
      Req.Test.stub(__MODULE__, &stub_message/1)
      model = %LLMDB.Model{provider: :planned_object_external, id: "external-model"}

      assert {:ok, _response} =
               ReqLLM.generate_object(model, "Generate a person", @schema,
                 api_key: "test-key",
                 req_http_options: [plug: {Req.Test, __MODULE__}]
               )

      assert Enum.reverse(collect_external([])) == [
               {:prepare_request, :object, "external-model"},
               {:translate_options, :chat},
               {:attach, "external-model"}
             ]
    end
  end

  describe "a provider registered as :openai" do
    setup do
      on_exit(fn -> ReqLLM.Providers.register(OpenAI) end)
      {:ok, :openai} = ReqLLM.Providers.register(OverrideOpenAI)
      :ok
    end

    test "receives the v1 callback from generate_object" do
      assert {:error, :override_v1} =
               ReqLLM.generate_object(@chat_model, "Generate a person", @schema,
                 api_key: "test-key"
               )

      assert_received {:override_prepared, :object, "gpt-4-0125-preview", %ReqLLM.Context{}, opts}
      assert opts[:api_key] == "test-key"
      assert %{schema: @schema} = opts[:compiled_schema]
    end

    test "is rejected the same way on both paths after the plan was built", %{
      compiled: compiled,
      models: models
    } do
      model = Enum.find(models, &(&1.id == "gpt-4o"))
      opts = [api_key: "test-key", compiled_schema: compiled]

      ReqLLM.Providers.register(OpenAI)
      assert {:ok, plan} = RequestPlan.from_resolved(model, :object, OpenAI, opts, :req)
      {:ok, :openai} = ReqLLM.Providers.register(OverrideOpenAI)

      planned = outcome(fn -> Runtime.prepare(plan, "Generate a person") end)
      v1 = outcome(fn -> OpenAI.prepare_request(:object, model, "Generate a person", opts) end)

      assert planned == v1
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} = planned
    end
  end

  @doc false
  def planned(model, opts) do
    with {:ok, plan} <- RequestPlan.from_resolved(model, :object, OpenAI, opts, :req) do
      Runtime.prepare(plan, "Generate a person")
    end
  end

  defp wire_body(request) do
    encoded = OpenAI.encode_body(request)

    case encoded.options[:json] do
      nil -> Jason.decode!(encoded.body, keys: :atoms)
      json -> json
    end
  end

  defp api_module("/responses"), do: ReqLLM.Providers.OpenAI.ResponsesAPI
  defp api_module("/chat/completions"), do: ReqLLM.Providers.OpenAI.ChatAPI

  defp stub_message(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = Jason.decode!(raw)
    path = String.replace_prefix(conn.request_path, "/v1", "")
    send(self(), {:wire, path, body})
    tool? = inspect(body["tools"]) =~ "structured_output"
    json = Jason.encode!(%{"name" => "Alice", "age" => 30})

    resp =
      case {path, tool?} do
        {"/responses", true} ->
          responses([
            %{
              "type" => "function_call",
              "id" => "fc_1",
              "call_id" => "call_1",
              "name" => "structured_output",
              "arguments" => json,
              "status" => "completed"
            }
          ])

        {"/responses", false} ->
          responses([
            %{
              "type" => "message",
              "id" => "msg_1",
              "role" => "assistant",
              "status" => "completed",
              "content" => [%{"type" => "output_text", "text" => json, "annotations" => []}]
            }
          ])

        {_chat, true} ->
          chat(%{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call_1",
                "type" => "function",
                "function" => %{"name" => "structured_output", "arguments" => json}
              }
            ]
          })

        {_chat, false} ->
          chat(%{"role" => "assistant", "content" => json})
      end

    Req.Test.json(conn, Map.put(resp, "model", body["model"]))
  end

  defp responses(output) do
    %{
      "id" => "resp_1",
      "object" => "response",
      "status" => "completed",
      "output" => output,
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7, "total_tokens" => 18}
    }
  end

  defp chat(message) do
    %{
      "id" => "chatcmpl-1",
      "object" => "chat.completion",
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => "stop"}],
      "usage" => %{"prompt_tokens" => 11, "completion_tokens" => 7, "total_tokens" => 18}
    }
  end

  defp collect_external(acc) do
    receive do
      {:external, :prepare_request, operation, model_id} ->
        collect_external([{:prepare_request, operation, model_id} | acc])

      {:external, :translate_options, operation} ->
        collect_external([{:translate_options, operation} | acc])

      {:external, :attach, model_id} ->
        collect_external([{:attach, model_id} | acc])
    after
      0 -> acc
    end
  end

  defp traced_calls(mfas, fun), do: elem(CallTrace.calls(mfas, fun), 1)

  defp traced_calls_with_result(mfas, fun), do: CallTrace.calls(mfas, fun)

  defp calls_to(calls, module, function), do: CallTrace.calls_to(calls, module, function)

  defp outcome(fun) do
    comparable_result(fun.())
  rescue
    exception -> {:raised, exception.__struct__, Exception.message(exception)}
  end

  @doc false
  def comparable(%Req.Request{} = request) do
    private =
      request.private
      |> Map.delete(:req_llm_request_id)
      |> Map.update!(:req_llm_telemetry, &Map.delete(&1, :request_id))

    encoded = OpenAI.encode_body(request)
    refute is_nil(encoded.options[:json] || encoded.body)

    {request.url, request.method, request.headers, request.options, private,
     Keyword.keys(request.request_steps), Keyword.keys(request.response_steps),
     encoded.options[:json], encoded.body}
  end

  @doc false
  def comparable_result({:ok, %Req.Request{} = request}), do: {:ok, comparable(request)}

  def comparable_result({:error, %{stacktrace: _} = error}),
    do: {:error, %{error | stacktrace: nil}}

  def comparable_result(result), do: result
end

defmodule ReqLLM.Providers.OpenAIPlannedObjectParityTest do
  @moduledoc """
  Compares the planned and v1 object requests for every catalog OpenAI model. It
  changes no global state, so it runs async while the module above stays synchronous.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Providers.OpenAIPlannedObjectRequestTest, as: Shared

  setup do
    Shared.fixtures()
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
      [api_key: "test-key", provider_options: [openai_stream_transport: :websocket]],
      [api_key: "test-key", req_http_options: [headers: [{"x-custom", "1"}]]],
      [api_key: "test-key", tools: [tool]],
      [api_key: "test-key", openai_structured_output_mode: :tool_strict],
      [api_key: "test-key", openai_structured_output_mode: :json_schema, tools: [tool]],
      [api_key: "test-key", provider_options: [openai_json_schema_strict: false]],
      [api_key: "test-key", operation: :embedding],
      [api_key: "test-key", operation: nil]
    ]

    for model <- models, opts <- option_sets do
      opts = Keyword.put(opts, :compiled_schema, compiled)

      assert Shared.comparable_result(Shared.planned(model, opts)) ==
               Shared.comparable_result(
                 OpenAI.prepare_request(:object, model, "Generate a person", opts)
               )
    end
  end
end

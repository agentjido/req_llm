defmodule ReqLLM.RequestPlan.CompatibilityTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.{Anthropic, OpenAI}
  alias ReqLLM.RequestPlan

  for {provider, protocol, surface, provider_module, api_module, path} <- [
        {:openai, "openai_responses", :openai_responses, OpenAI, OpenAI.ResponsesAPI,
         "/responses"},
        {:openai, "openai_chat", :openai_chat_completions, OpenAI, OpenAI.ChatAPI,
         "/chat/completions"},
        {:anthropic, "anthropic_messages", :anthropic_messages, Anthropic, Anthropic,
         "/v1/messages"}
      ],
      operation <- [:chat, :object],
      {stream, transport} <- [{false, :finch}, {true, :finch}] do
    @provider provider
    @protocol protocol
    @surface surface
    @provider_module provider_module
    @api_module api_module
    @path path
    @operation operation
    @stream stream
    @transport transport

    test "pins #{@surface} #{@operation} stream=#{@stream} #{@transport} plans and diagnostics" do
      model =
        ReqLLM.model!(%{
          provider: @provider,
          id: "custom-model",
          extra: %{wire: %{protocol: @protocol}}
        })

      input = %RequestPlan.Input{
        operation: @operation,
        model: model,
        input: nil,
        options: [stream: @stream]
      }

      assert RequestPlan.from_input(
               input,
               @provider_module,
               :declared,
               operation_policy: false
             ) ==
               {:ok,
                %RequestPlan{
                  model: model,
                  operation: @operation,
                  provider: @provider,
                  surface: @surface,
                  transport: @transport,
                  options: [stream: @stream],
                  provider_module: @provider_module,
                  api_module: @api_module,
                  warnings: [],
                  execution: %ReqLLM.Provider.ResolvedExecution{
                    host: @provider,
                    provider_module: @provider_module,
                    api_module: @api_module,
                    transport: @transport,
                    result_policy: nil
                  }
                }}

      assert ReqLLM.plan(model, @operation, stream: @stream) ==
               {:ok,
                %{
                  model: %{provider: @provider, id: "custom-model"},
                  operation: @operation,
                  surface: @surface,
                  transport: @transport,
                  route: %{method: :post, path: @path},
                  options: %{canonical: [:stream], translated: [:stream]},
                  fallbacks: [],
                  warnings: []
                }}
    end
  end

  defmodule GuardedRouter do
    @behaviour ReqLLM.Router

    defstruct [:test_pid]

    @impl true
    def resolve(%__MODULE__{test_pid: test_pid}, _request) do
      send(test_pid, :router_called)
      {:ok, %{provider: :openai, id: "gpt-4o-mini"}}
    end
  end

  test "pins the unsupported-operation errors at both planning boundaries" do
    model = ReqLLM.model!("openai:gpt-4o-mini")
    input = %RequestPlan.Input{operation: :image, model: model, input: nil, options: []}

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             RequestPlan.from_input(input, OpenAI, :declared, operation_policy: false)

    assert parameter == "request planning supports only :chat and :object operations, got: :image"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             ReqLLM.plan("openai:gpt-4o-mini", :image)

    assert parameter == "request planning supports only :chat and :object operations"
  end

  test "declared-surface provider callers keep V1 operation errors and model-first validation" do
    openai_model = %{provider: :openai, id: "gpt-4o-mini"}
    anthropic_model = %{provider: :anthropic, id: "claude-sonnet-4-5"}

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: openai_param}} =
             OpenAI.prepare_request(:chat, openai_model, "hi", operation: :unknown)

    assert openai_param ==
             "request planning supports only :chat and :object operations, got: :unknown"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: anthropic_param}} =
             Anthropic.prepare_request(:chat, anthropic_model, "hi", operation: :unknown)

    assert anthropic_param ==
             "request planning supports only :chat and :object operations, got: :unknown"

    assert {:error, %ReqLLM.Error.Validation.Error{}} =
             OpenAI.prepare_request(:chat, %{id: "missing-provider"}, "hi", %{})

    assert {:error, %ReqLLM.Error.Validation.Error{}} =
             Anthropic.prepare_request(:chat, %{id: "missing-provider"}, "hi", %{})
  end

  test "declared-surface provider callbacks and ReqLLM.plan/3 do not execute Routers" do
    router = %GuardedRouter{test_pid: self()}
    {:ok, context} = ReqLLM.Context.normalize("hi", [])

    assert_raise KeyError, fn ->
      OpenAI.prepare_request(:chat, router, "hi", api_key: "k")
    end

    assert_raise KeyError, fn ->
      OpenAI.prepare_request(:chat, router, context, api_key: "k", stream: true)
    end

    assert_raise KeyError, fn ->
      OpenAI.attach_websocket_stream(router, context, api_key: "k")
    end

    assert_raise KeyError, fn ->
      Anthropic.prepare_request(:chat, router, "hi", api_key: "k")
    end

    assert_raise KeyError, fn ->
      Anthropic.prepare_request(:chat, router, context, api_key: "k", stream: true)
    end

    assert_raise KeyError, fn ->
      ReqLLM.plan(router, :chat)
    end

    refute_received :router_called
  end
end

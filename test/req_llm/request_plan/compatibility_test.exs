defmodule ReqLLM.RequestPlan.CompatibilityTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Providers.{Anthropic, OpenAI}
  alias ReqLLM.RequestPlan

  @routes [
    {:openai, :openai_responses, :openai_responses, OpenAI, OpenAI.ResponsesAPI,
     OpenAI.ResponsesAPI.ResponseBuilder, "/responses"},
    {:openai, :openai_chat, :openai_chat_completions, OpenAI, OpenAI.ChatAPI,
     Defaults.ResponseBuilder, "/chat/completions"},
    {:anthropic, :anthropic_messages, :anthropic_messages, Anthropic, Anthropic,
     Anthropic.ResponseBuilder, "/v1/messages"}
  ]

  for {provider, protocol, surface, provider_module, api_module, builder, path} <- @routes,
      operation <- [:chat, :object],
      stream <- [false, true] do
    @builder builder
    @provider provider
    @protocol protocol
    @surface surface
    @provider_module provider_module
    @api_module api_module
    @path path
    @operation operation
    @stream stream
    @transport :finch

    test "pins #{@surface} #{@operation} stream=#{@stream} #{@transport} plans and diagnostics" do
      model =
        ReqLLM.model!(%{
          provider: @provider,
          id: "custom-model",
          extra: %{wire: %{protocol: Atom.to_string(@protocol)}}
        })

      input = %RequestPlan.Input{
        operation: @operation,
        model: model,
        input: nil,
        options: [stream: @stream]
      }

      assert @provider_module.resolved_wire_protocol(model, @operation, input.options) ==
               @protocol

      assert ReqLLM.Provider.ResponseBuilder.for_model(model) == @builder

      expected = %RequestPlan{
        model: model,
        operation: @operation,
        provider: @provider,
        surface: @surface,
        transport: @transport,
        options: [stream: @stream],
        provider_module: @provider_module,
        api_module: @api_module,
        warnings: [],
        mode: if(@stream, do: :stream, else: :buffered),
        wire_protocol: @protocol,
        stream_decoder: @api_module,
        response_builder: @builder
      }

      assert RequestPlan.from_input(input, @provider_module, :declared) == {:ok, expected}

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
             RequestPlan.from_input(input, OpenAI, :declared)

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

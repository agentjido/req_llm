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
      {stream, transport} <- [{false, :req}, {true, :finch}] do
    @provider provider
    @protocol protocol
    @surface surface
    @provider_module provider_module
    @api_module api_module
    @path path
    @stream stream
    @transport transport

    test "pins #{@surface} #{@transport} plans and diagnostics" do
      model =
        ReqLLM.model!(%{
          provider: @provider,
          id: "custom-model",
          extra: %{wire: %{protocol: @protocol}}
        })

      for operation <- [:chat, :object] do
        assert {:ok, selected} = RequestPlan.build(model, operation, stream: @stream)

        assert selected == %RequestPlan{
                 model: model,
                 operation: operation,
                 provider: @provider,
                 surface: @surface,
                 transport: @transport,
                 options: [stream: @stream],
                 provider_module: @provider_module,
                 api_module: @api_module,
                 warnings: []
               }

        assert RequestPlan.from_resolved(
                 model,
                 operation,
                 @provider_module,
                 [stream: @stream],
                 @transport
               ) == {:ok, selected}

        if @stream do
          assert RequestPlan.from_stream(model, operation, @provider_module, stream: true) ==
                   {:ok, selected}

          assert RequestPlan.from_resolved_stream(
                   model,
                   operation,
                   @provider_module,
                   [stream: true],
                   @transport
                 ) == {:ok, selected}
        end

        assert ReqLLM.plan(model, operation, stream: @stream) ==
                 {:ok,
                  %{
                    model: %{provider: @provider, id: "custom-model"},
                    operation: operation,
                    surface: @surface,
                    transport: @transport,
                    route: %{method: :post, path: @path},
                    options: %{canonical: [:stream], translated: [:stream]},
                    fallbacks: [],
                    warnings: []
                  }}
      end
    end
  end

  test "pins the unsupported-operation errors at both planning boundaries" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             RequestPlan.build("openai:gpt-4o-mini", :image)

    assert parameter == "request planning supports only :chat and :object operations, got: :image"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             ReqLLM.plan("openai:gpt-4o-mini", :image)

    assert parameter == "request planning supports only :chat and :object operations"
  end
end

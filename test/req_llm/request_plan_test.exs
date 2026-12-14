defmodule ReqLLM.RequestPlanTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input

  describe "from_input/4 :declared" do
    test "plans OpenAI Responses without changing caller options" do
      assert {:ok, plan} =
               plan_declared("openai:gpt-4o-mini", :chat,
                 max_tokens: 100,
                 temperature: 0.2
               )

      assert %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"} = plan.model
      assert plan.operation == :chat
      assert plan.provider == :openai
      assert plan.surface == :openai_responses
      assert plan.transport == :finch
      assert plan.provider_module == ReqLLM.Providers.OpenAI
      assert plan.api_module == ReqLLM.Providers.OpenAI.ResponsesAPI
      assert plan.options == [max_tokens: 100, temperature: 0.2]
      assert plan.warnings == []
    end

    test "plans inferred OpenAI Chat Completions and Finch streaming" do
      assert {:ok, plan} =
               plan_declared("openai:chat-latest", :chat,
                 temperature: 0.3,
                 stream: true
               )

      assert plan.surface == :openai_chat_completions
      assert plan.transport == :finch
      assert plan.api_module == ReqLLM.Providers.OpenAI.ChatAPI

      assert plan.warnings == [
               "Defaulted to OpenAI Chat Completions because model wire metadata is absent"
             ]
    end

    test "plans Anthropic Messages over Finch" do
      assert {:ok, plan} =
               plan_declared("anthropic:claude-sonnet-4-5-20250929", :object, stream: true)

      assert plan.operation == :object
      assert plan.provider == :anthropic
      assert plan.surface == :anthropic_messages
      assert plan.transport == :finch
      assert plan.provider_module == ReqLLM.Providers.Anthropic
      assert plan.api_module == ReqLLM.Providers.Anthropic
      assert plan.warnings == []
    end

    test "equivalent model inputs and option order produce equal plans" do
      model = ReqLLM.model!("openai:gpt-4o-mini")

      assert {:ok, from_string} =
               plan_declared("openai:gpt-4o-mini", :chat,
                 temperature: 0.2,
                 max_tokens: 64
               )

      assert {:ok, from_tuple} =
               plan_declared(
                 {:openai, "gpt-4o-mini", [max_tokens: 64, temperature: 0.2]},
                 :chat
               )

      assert {:ok, from_model} =
               plan_declared(model, :chat, max_tokens: 64, temperature: 0.2)

      assert from_string == from_tuple
      assert from_tuple == from_model
    end

    test "inline specs and their resolved models produce equal plans" do
      model_spec = %{
        provider: :openai,
        id: "custom-chat",
        base_url: "https://llm.example.test/v1",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      assert {:error, :not_found} = LLMDB.model({:openai, "custom-chat"})
      model = ReqLLM.model!(model_spec)
      assert {:ok, plan} = plan_declared(model_spec, :chat, temperature: 0.4)
      assert {:ok, ^plan} = plan_declared(model, :chat, temperature: 0.4)
      assert plan.model.id == "custom-chat"
      assert plan.model.base_url == "https://llm.example.test/v1"
      assert plan.surface == :openai_chat_completions
      assert plan.options == [temperature: 0.4]
    end

    test "normalizes raw model structs like current execution" do
      raw_model = %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"}

      assert {:ok, plan} = plan_declared(raw_model, :chat)

      assert plan.model.id == "gpt-4o-mini"
      assert plan.model.model == "gpt-4o-mini"
      assert plan.model.family == "gpt-4o"
      assert plan.model.extra.wire.protocol == "openai_responses"
      assert plan.surface == :openai_responses
    end

    test "keeps planning warnings in deterministic source order" do
      model_input =
        {:openai, "chat-latest", [stream_transport: :http, unsupported_default: true]}

      assert capture_io(:stderr, fn ->
               send(
                 self(),
                 plan_declared(model_input, :chat,
                   provider_options: [openai_stream_transport: :websocket]
                 )
               )
             end) == ""

      assert_received {:ok, plan}

      assert plan.warnings == [
               "Ignoring tuple model defaults for chat: :stream_transport is controlled by the operation boundary, not the model, :unsupported_default is not accepted by this operation. Pass only documented chat options; explicit call options take precedence.",
               "Defaulted to OpenAI Chat Completions because model wire metadata is absent",
               "Ignored streaming transport selection for a non-streaming request plan"
             ]
    end

    test "selects WebSocket only for streaming OpenAI Responses" do
      assert {:ok, plan} =
               plan_declared("openai:gpt-4o-mini", :chat,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert plan.surface == :openai_responses
      assert plan.transport == :websocket
    end

    test "does not treat the internal transport flag as the provider selector" do
      assert {:ok, plan} =
               plan_declared("openai:gpt-4o-mini", :chat,
                 stream: true,
                 stream_transport: :websocket
               )

      assert plan.transport == :finch
    end

    test "rejects an unsupported operation before execution" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               plan_declared("openai:gpt-4o-mini", :image)

      assert Exception.message(error) =~ "supports only :chat and :object"
    end

    test "rejects a provider and wire protocol mismatch" do
      model = %{
        provider: :anthropic,
        id: "custom-claude",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               plan_declared(model, :chat)

      assert Exception.message(error) =~ "wire protocol \"openai_chat\" is invalid"
    end

    test "rejects WebSocket for OpenAI Chat Completions" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               plan_declared("openai:chat-latest", :chat,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert Exception.message(error) =~
               "WebSocket transport is not supported by OpenAI Chat Completions"
    end

    test "rejects WebSocket for Anthropic Messages" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               plan_declared("anthropic:claude-sonnet-4-5-20250929", :chat,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert Exception.message(error) =~
               "WebSocket transport is not supported by Anthropic Messages"
    end

    test "rejects invalid stream settings with typed errors" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = stream_error} =
               plan_declared("openai:gpt-4o-mini", :chat, stream: :yes)

      assert Exception.message(stream_error) =~ ":stream must be a boolean"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = transport_error} =
               plan_declared("openai:gpt-4o-mini", :chat,
                 stream: true,
                 stream_transport: :udp
               )

      assert Exception.message(transport_error) =~ "unsupported internal stream transport"
    end
  end

  defp plan_declared(model_input, operation, opts \\ []) do
    with {merged_opts, input_warnings} <-
           ReqLLM.Model.Input.merge_tuple_defaults_with_warnings(model_input, operation, opts),
         {:ok, %LLMDB.Model{} = model} <- resolve_plan_model(model_input),
         {:ok, provider_module} <- ReqLLM.provider(model.provider) do
      input = %Input{operation: operation, model: model, input: nil, options: merged_opts}

      RequestPlan.from_input(input, provider_module, :declared, input_warnings: input_warnings)
    end
  end

  defp resolve_plan_model(%LLMDB.Model{} = model), do: ReqLLM.model(model)
  defp resolve_plan_model(%{} = model) when not is_struct(model), do: ReqLLM.model(model)

  defp resolve_plan_model(model_input) do
    with {:ok, %LLMDB.Model{} = model} <- ReqLLM.model(model_input) do
      ReqLLM.model(model)
    end
  end

  test "malformed provider keys do not expose protected values" do
    marker = "PRIVATE_DIAGNOSTIC_VALUE"

    for key <- [%{api_key: marker}, {marker, :key}, [marker], marker] do
      assert {:error, error} =
               ReqLLM.plan("openai:gpt-4o", :chat, provider_options: [openai: %{key => true}])

      refute Exception.message(error) =~ marker
    end

    assert {:error, error} =
             ReqLLM.plan("openai:gpt-4o", :chat,
               provider_options: [openai: %{"unknown_normal_name" => true}]
             )

    assert Exception.message(error) =~ "provider option"
  end
end

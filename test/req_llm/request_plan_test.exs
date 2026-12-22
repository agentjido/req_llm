defmodule ReqLLM.RequestPlanTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias ReqLLM.RequestPlan

  describe "build/3" do
    test "plans OpenAI Responses without changing caller options" do
      assert {:ok, plan} =
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 max_tokens: 100,
                 temperature: 0.2
               )

      assert %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"} = plan.model
      assert plan.operation == :chat
      assert plan.provider == :openai
      assert plan.surface == :openai_responses
      assert plan.transport == :req
      assert plan.provider_module == ReqLLM.Providers.OpenAI
      assert plan.api_module == ReqLLM.Providers.OpenAI.ResponsesAPI
      assert plan.options == [max_tokens: 100, temperature: 0.2]
      assert plan.warnings == []
    end

    test "plans inferred OpenAI Chat Completions and Finch streaming" do
      assert {:ok, plan} =
               RequestPlan.build("openai:chat-latest", :chat,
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
               RequestPlan.build("anthropic:claude-sonnet-4-5-20250929", :object, stream: true)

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
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 temperature: 0.2,
                 max_tokens: 64
               )

      assert {:ok, from_tuple} =
               RequestPlan.build(
                 {:openai, "gpt-4o-mini", [max_tokens: 64, temperature: 0.2]},
                 :chat
               )

      assert {:ok, from_model} =
               RequestPlan.build(model, :chat, max_tokens: 64, temperature: 0.2)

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

      model = ReqLLM.model!(model_spec)

      assert RequestPlan.build(model_spec, :chat, temperature: 0.4) ==
               RequestPlan.build(model, :chat, temperature: 0.4)
    end

    test "normalizes raw model structs like current execution" do
      raw_model = %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"}

      assert {:ok, plan} = RequestPlan.build(raw_model, :chat)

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
                 RequestPlan.build(model_input, :chat,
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
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert plan.surface == :openai_responses
      assert plan.transport == :websocket
    end

    test "does not treat the internal transport flag as the provider selector" do
      assert {:ok, plan} =
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 stream: true,
                 stream_transport: :websocket
               )

      assert plan.transport == :finch
    end

    test "rejects an unsupported operation before execution" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               RequestPlan.build("openai:gpt-4o-mini", :image)

      assert Exception.message(error) =~ "supports only :chat and :object"
    end

    test "rejects a provider and wire protocol mismatch" do
      model = %{
        provider: :anthropic,
        id: "custom-claude",
        extra: %{wire: %{protocol: "openai_chat"}}
      }

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               RequestPlan.build(model, :chat)

      assert Exception.message(error) =~ "wire protocol \"openai_chat\" is invalid"
    end

    test "rejects WebSocket for OpenAI Chat Completions" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               RequestPlan.build("openai:chat-latest", :chat,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert Exception.message(error) =~
               "WebSocket transport is not supported by OpenAI Chat Completions"
    end

    test "rejects WebSocket for Anthropic Messages" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               RequestPlan.build("anthropic:claude-sonnet-4-5-20250929", :chat,
                 stream: true,
                 provider_options: [openai_stream_transport: :websocket]
               )

      assert Exception.message(error) =~
               "WebSocket transport is not supported by Anthropic Messages"
    end

    test "rejects invalid stream settings with typed errors" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = stream_error} =
               RequestPlan.build("openai:gpt-4o-mini", :chat, stream: :yes)

      assert Exception.message(stream_error) =~ ":stream must be a boolean"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = transport_error} =
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 stream: true,
                 stream_transport: :udp
               )

      assert Exception.message(transport_error) =~ "unsupported internal stream transport"
    end
  end

  describe "repeated resolution" do
    test "the planned model is the twice-resolved model, not the first resolution" do
      first = ReqLLM.model!("openai:gpt-4o-mini")
      twice = ReqLLM.model!(first)

      assert {:ok, plan} = RequestPlan.build("openai:gpt-4o-mini", :chat)

      assert first.provider_model_id == nil
      assert plan.model.provider_model_id == "gpt-4o-mini"
      assert plan.model == twice
      assert plan.model != first
      assert ReqLLM.model!(plan.model) == plan.model
    end

    test "planning the planned model with the planned options reproduces the plan" do
      cases = [
        {"openai:gpt-4o-mini", [max_tokens: 64, temperature: 0.2]},
        {"openai:chat-latest",
         [temperature: 0.3, provider_options: [openai: [openai_stream_transport: :websocket]]]},
        {"openai:gpt-4o-mini",
         [stream?: true, max_tokens: 10, provider_options: %{"reasoning_summary" => "auto"}]},
        {"anthropic:claude-sonnet-4-5-20250929", [stream: true, max_tokens: 32]},
        {%{
           provider: :openai,
           id: "custom-chat",
           extra: %{wire: %{protocol: "openai_chat"}}
         }, [temperature: 0.4]}
      ]

      for {input, opts} <- cases do
        assert {:ok, first} = RequestPlan.build(input, :chat, opts)
        assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)
        assert {:ok, third} = RequestPlan.build(second.model, :chat, second.options)

        assert second == first
        assert third == second
      end
    end

    test "option order is canonicalized by the first plan and stable afterwards" do
      assert {:ok, first} =
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 temperature: 0.2,
                 provider_options: [reasoning_summary: "auto"],
                 max_tokens: 5,
                 stream?: false
               )

      assert first.options == [
               max_tokens: 5,
               provider_options: [reasoning_summary: "auto"],
               stream: false,
               temperature: 0.2
             ]

      assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)
      assert second.options == first.options
    end

    test "tuple defaults are merged into the plan options and their warnings are not repeated" do
      input = {:openai, "chat-latest", [temperature: 0.9, unsupported_default: true]}

      assert {:ok, first} = RequestPlan.build(input, :chat, max_tokens: 4)
      assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)

      assert first.options == [max_tokens: 4, temperature: 0.9]
      assert second.options == first.options

      assert first.warnings == [
               "Ignoring tuple model defaults for chat: :unsupported_default is not accepted by this operation. Pass only documented chat options; explicit call options take precedence.",
               "Defaulted to OpenAI Chat Completions because model wire metadata is absent"
             ]

      assert second.warnings == [
               "Defaulted to OpenAI Chat Completions because model wire metadata is absent"
             ]
    end

    test "surface and transport warnings are recomputed on every build, not accumulated" do
      opts = [provider_options: [openai: [openai_stream_transport: :websocket]]]

      assert {:ok, first} = RequestPlan.build("openai:chat-latest", :chat, opts)
      assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)
      assert {:ok, third} = RequestPlan.build(second.model, :chat, second.options)

      expected = [
        "Defaulted to OpenAI Chat Completions because model wire metadata is absent",
        "Ignored streaming transport selection for a non-streaming request plan"
      ]

      assert first.warnings == expected
      assert second.warnings == expected
      assert third.warnings == expected
    end

    test "namespace warnings appear once in the plan and not when its options are planned again" do
      opts = [
        provider_options: [
          reasoning_summary: "auto",
          openai: [reasoning_summary: "detailed"]
        ]
      ]

      assert {:ok, first} = RequestPlan.build("openai:gpt-4o-mini", :chat, opts)
      assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)

      assert [warning] = first.warnings
      assert warning =~ "namespaced values took precedence for :reasoning_summary"
      assert first.options[:provider_options] == [reasoning_summary: "detailed"]
      assert second.options == first.options
      assert second.warnings == []
    end

    test "application defaults re-warn every time the plan options are planned again" do
      previous = Application.fetch_env(:req_llm, :openai)

      Application.put_env(:req_llm, :openai,
        provider_options: [
          reasoning_summary: "auto",
          openai: [openai_json_schema_strict: false]
        ]
      )

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:req_llm, :openai, value)
          :error -> Application.delete_env(:req_llm, :openai)
        end
      end)

      assert {:ok, first} = RequestPlan.build("openai:gpt-4o-mini", :chat, max_tokens: 5)
      assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)
      assert {:ok, third} = RequestPlan.build(second.model, :chat, second.options)

      assert [warning] = first.warnings
      assert warning =~ "Mixed legacy flat provider_options"
      assert second.warnings == first.warnings
      assert third.warnings == first.warnings

      assert first.options[:provider_options] == [
               openai_json_schema_strict: false,
               reasoning_summary: "auto"
             ]

      assert second.options == first.options
      assert third.options == first.options
    end

    test "building a plan logs nothing even when it reports warnings" do
      log =
        capture_log(fn ->
          output =
            capture_io(:stderr, fn ->
              assert {:ok, %{warnings: [_ | _]}} =
                       RequestPlan.build("openai:chat-latest", :chat,
                         provider_options: [openai_stream_transport: :websocket]
                       )
            end)

          assert output == ""
        end)

      assert log == ""
    end

    test "catalog-only and disabled-operation errors are identical for raw and repeated models" do
      catalog_only = %LLMDB.Model{provider: :openai, id: "gpt-4o-mini", catalog_only: true}

      chat_off = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4o-mini",
        execution: %{text: %{supported: false}}
      }

      object_off =
        %LLMDB.Model{
          provider: :openai,
          id: "gpt-4o-mini",
          execution: %{object: %{supported: false}}
        }

      cases = [
        {catalog_only, :chat, "the model is catalog-only"},
        {catalog_only, :object, "the model is catalog-only"},
        {chat_off, :chat, "the model does not support :chat"},
        {object_off, :object, "the model does not support :object"}
      ]

      for {raw, operation, message} <- cases do
        once = ReqLLM.model!(raw)
        twice = ReqLLM.model!(once)

        for input <- [raw, once, twice, Map.from_struct(raw)] do
          assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^message}} =
                   RequestPlan.build(input, operation, stream: true)
        end
      end
    end

    test "a disabled operation does not block the other operation on repeated models" do
      chat_off = %LLMDB.Model{
        provider: :openai,
        id: "gpt-4o-mini",
        execution: %{text: %{supported: false}}
      }

      once = ReqLLM.model!(chat_off)

      for input <- [chat_off, once, ReqLLM.model!(once)] do
        assert {:ok, %RequestPlan{operation: :object}} = RequestPlan.build(input, :object)
      end
    end

    test "an unsupported operation is rejected before the catalog-only check" do
      catalog_only = %LLMDB.Model{provider: :openai, id: "gpt-4o-mini", catalog_only: true}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               RequestPlan.build(catalog_only, :image)

      assert Exception.message(error) =~ "supports only :chat and :object"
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

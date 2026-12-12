defmodule ReqLLM.RequestPlan.ResolvedTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers
  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input

  defmodule StreamProvider do
    def stream_transport(_model, opts), do: Keyword.fetch!(opts, :selected_transport)
  end

  defp resolved_input(model, operation, opts \\ []) do
    %Input{operation: operation, model: model, input: nil, options: opts}
  end

  @protocols %{chat: :google_gemini, rerank: :cohere_rerank}
  @builders %{
    google: Providers.Google.ResponseBuilder,
    google_vertex: Providers.Google.ResponseBuilder,
    minimax: Providers.Minimax.ResponseBuilder
  }

  for {operation, provider, provider_module} <- [
        {:chat, :google, Providers.Google},
        {:object, :amazon_bedrock, Providers.AmazonBedrock},
        {:embedding, :openai, Providers.OpenAI},
        {:image, :openai, Providers.OpenAI},
        {:speech, :elevenlabs, Providers.ElevenLabs},
        {:transcription, :openai, Providers.OpenAI},
        {:rerank, :cohere, Providers.Cohere},
        {:ocr, :google_vertex, Providers.GoogleVertex},
        {:video, :minimax, Providers.Minimax},
        {:video_query, :minimax, Providers.Minimax},
        {:video_upload, :minimax, Providers.Minimax},
        {:video_retrieve, :minimax, Providers.Minimax},
        {:compact, :openai, Providers.OpenAI},
        {:evaluate, :openai, Providers.OpenAI}
      ] do
    @operation operation
    @provider provider
    @provider_module provider_module
    @wire Map.get(@protocols, operation, :provider)
    @builder Map.get(@builders, provider, ReqLLM.Provider.Defaults.ResponseBuilder)

    test "represents the resolved #{@provider} #{@operation} callback path" do
      model = LLMDB.Model.new!(%{provider: @provider, id: "custom-model"})
      opts = [receive_timeout: 1234, provider_options: [custom_option: "unchanged"]]

      assert @provider_module.resolved_wire_protocol(model, @operation, opts) == @wire

      unless @provider == :amazon_bedrock do
        assert ReqLLM.Provider.ResponseBuilder.for_model(model) == @builder
      end

      expected = %RequestPlan{
        model: model,
        operation: @operation,
        provider: @provider,
        provider_module: @provider_module,
        api_module: @provider_module,
        surface: :provider,
        transport: :finch,
        options: opts,
        warnings: [],
        mode: :buffered,
        wire_protocol: @wire,
        stream_decoder: @provider_module,
        response_builder: @builder
      }

      input = resolved_input(model, @operation, opts)
      assert RequestPlan.from_input(input, @provider_module, :finch) == {:ok, expected}
    end
  end

  test "reuses the existing OpenAI and Anthropic surface decisions" do
    for {provider, id, host, api} <- [
          {:openai, "gpt-4o-mini", Providers.OpenAI, Providers.OpenAI.ResponsesAPI},
          {:openai, "chat-latest", Providers.OpenAI, Providers.OpenAI.ChatAPI},
          {:anthropic, "claude-sonnet-4-5-20250929", Providers.Anthropic, Providers.Anthropic}
        ],
        operation <- [:chat, :object],
        stream <- [false, true] do
      model = ReqLLM.model!(%{provider: provider, id: id})
      input = resolved_input(model, operation, stream: stream)
      assert {:ok, plan} = RequestPlan.from_input(input, host, :finch)
      assert {:ok, ^plan} = RequestPlan.from_input(input, host, :declared)
      assert plan.api_module == api
      assert plan.mode == if(stream, do: :stream, else: :buffered)
    end
  end

  test "preserves typed surface errors for OpenAI and Anthropic chat and object plans" do
    for {provider, provider_module, protocol} <- [
          {:openai, Providers.OpenAI, "anthropic_messages"},
          {:anthropic, Providers.Anthropic, "openai_chat"}
        ],
        operation <- [:chat, :object] do
      model =
        LLMDB.Model.new!(%{
          provider: provider,
          id: "custom-model",
          extra: %{wire: %{protocol: protocol}}
        })

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               RequestPlan.from_input(resolved_input(model, operation), provider_module, :finch)

      assert parameter ==
               "wire protocol #{inspect(protocol)} is invalid for provider #{inspect(provider)}"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: ^parameter}} =
               RequestPlan.from_input(
                 resolved_input(model, operation),
                 provider_module,
                 :declared
               )
    end
  end

  test "preserves WebSocket restrictions for OpenAI Chat Completions and Anthropic Messages" do
    for {provider, provider_module, protocol, surface_name} <- [
          {:openai, Providers.OpenAI, "openai_chat", "OpenAI Chat Completions"},
          {:anthropic, Providers.Anthropic, "anthropic_messages", "Anthropic Messages"}
        ],
        operation <- [:chat, :object] do
      model =
        LLMDB.Model.new!(%{
          provider: provider,
          id: "custom-model",
          extra: %{wire: %{protocol: protocol}}
        })

      opts = [stream: true, provider_options: [openai_stream_transport: :websocket]]

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               RequestPlan.from_input(
                 resolved_input(model, operation, opts),
                 provider_module,
                 :declared
               )

      assert parameter == "WebSocket transport is not supported by #{surface_name}"
    end
  end

  test "retains supported OpenAI Responses WebSocket plans" do
    model =
      ReqLLM.model!(%{
        provider: :openai,
        id: "custom-model",
        extra: %{wire: %{protocol: "openai_responses"}}
      })

    opts = [provider_options: [openai_stream_transport: :websocket], stream: true]

    assert {:ok, plan} =
             RequestPlan.from_input(
               resolved_input(model, :chat, opts),
               Providers.OpenAI,
               :declared
             )

    assert plan.surface == :openai_responses
    assert plan.transport == :websocket
    assert plan.options == opts
  end

  test "retains boundary options exactly without merging, sorting, or translating them" do
    model = LLMDB.Model.new!(%{provider: :google, id: "custom-model"})

    opts = [
      temperature: 0.3,
      provider_options: %{google: [custom_option: "value"]},
      temperature: 0.7,
      stream?: true
    ]

    assert {:ok, plan} =
             RequestPlan.from_input(resolved_input(model, :chat, opts), Providers.Google, :finch)

    assert plan.options == opts
    assert plan.model == model
    assert plan.transport == :finch
  end

  test "represents image streaming independently of the model's chat wire metadata" do
    model =
      LLMDB.Model.new!(%{
        provider: :openai,
        id: "gpt-image-1",
        extra: %{wire: %{protocol: "openai_responses"}}
      })

    assert {:ok, plan} =
             RequestPlan.from_input(
               resolved_input(model, :image, stream: true),
               Providers.OpenAI,
               :finch
             )

    assert plan.surface == :provider
    assert plan.api_module == Providers.OpenAI
    assert plan.transport == :finch
  end

  test "retains a selected custom provider and in-process transport without looking them up" do
    model = LLMDB.Model.new!(%{provider: :custom_provider, id: "private-model"})

    assert {:ok, plan} =
             RequestPlan.from_input(resolved_input(model, :chat), CustomProvider, :in_process)

    assert plan.provider == :custom_provider
    assert plan.provider_module == CustomProvider
    assert plan.api_module == CustomProvider
    assert plan.surface == :provider
    assert plan.transport == :in_process
  end

  test "retains the CatalogGateway module selected by the generation boundary" do
    model = LLMDB.Model.new!(%{provider: :perplexity, id: "private-model"})

    for operation <- [:chat, :object] do
      assert {:ok, plan} =
               RequestPlan.from_input(
                 resolved_input(model, operation),
                 Providers.CatalogGateway,
                 :finch
               )

      assert plan.provider == :perplexity
      assert plan.provider_module == Providers.CatalogGateway
      assert plan.surface == :provider
    end
  end

  test "retains the selected WebSocket transport for a provider-owned route" do
    model = LLMDB.Model.new!(%{provider: :openai_codex, id: "private-model"})

    assert {:ok, plan} =
             RequestPlan.from_input(
               resolved_input(model, :chat),
               Providers.OpenAICodex,
               :websocket
             )

    assert plan.transport == :websocket
    assert plan.surface == :provider
  end

  test "selects the current provider stream transport in the plan" do
    model = LLMDB.Model.new!(%{provider: :custom_provider, id: "private-model"})

    for {selected, planned} <- [
          {:http, :finch},
          {:websocket, :websocket},
          {:in_process, :in_process}
        ] do
      opts = [selected_transport: selected]

      assert {:ok, plan} =
               RequestPlan.from_input(resolved_input(model, :chat, opts), StreamProvider, :stream)

      assert plan.transport == planned
      assert plan.options == opts
      assert plan.provider_module == StreamProvider
    end
  end

  test "describes a provider-owned stream without rejecting its validation errors" do
    invalid_wire_model =
      LLMDB.Model.new!(%{
        provider: :openai,
        id: "invalid-wire",
        extra: %{wire: %{protocol: "unsupported"}}
      })

    assert {:ok, invalid_wire_plan} =
             RequestPlan.from_input(
               resolved_input(invalid_wire_model, :chat),
               Providers.OpenAI,
               :finch,
               stream?: true
             )

    assert invalid_wire_plan.surface == :provider
    assert invalid_wire_plan.api_module == Providers.OpenAI

    chat_model =
      LLMDB.Model.new!(%{
        provider: :openai,
        id: "gpt-4o",
        extra: %{wire: %{protocol: "openai_chat"}}
      })

    assert {:ok, websocket_plan} =
             RequestPlan.from_input(
               resolved_input(chat_model, :chat),
               Providers.OpenAI,
               :websocket
             )

    assert websocket_plan.surface == :openai_chat_completions
    assert websocket_plan.transport == :websocket
  end

  test "retains a custom provider stream operation" do
    model = LLMDB.Model.new!(%{provider: :custom_provider, id: "private-model"})

    assert {:ok, plan} =
             RequestPlan.from_stream_input(
               resolved_input(model, :custom_operation),
               CustomProvider,
               :finch
             )

    assert plan.operation == :custom_operation
    assert plan.surface == :provider
    assert plan.provider_module == CustomProvider
  end

  test "rejects unsupported operation and transport descriptors" do
    model = LLMDB.Model.new!(%{provider: :openai, id: "custom-model"})

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             RequestPlan.from_input(resolved_input(model, :unknown), Providers.OpenAI, :finch)

    assert parameter == "unsupported request-plan operation: :unknown"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             RequestPlan.from_input(resolved_input(model, :image), Providers.OpenAI, :udp)

    assert parameter == "unsupported request-plan transport: :udp"
  end

  test "rejects non-keyword options" do
    model = LLMDB.Model.new!(%{provider: :openai, id: "custom-model"})

    for opts <- [%{}, [:invalid], [{"key", true}]] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               RequestPlan.from_input(
                 resolved_input(model, :image, opts),
                 Providers.OpenAI,
                 :finch
               )
    end
  end
end

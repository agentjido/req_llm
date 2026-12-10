defmodule ReqLLM.RequestPlanRouterTest do
  use ExUnit.Case, async: true

  alias ReqLLM.ModelOperation
  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlan.Input
  alias ReqLLM.Router.Request

  defmodule SendingRouter do
    @behaviour ReqLLM.Router

    defstruct [:result, :test_pid]

    @impl true
    def resolve(%__MODULE__{result: result, test_pid: test_pid}, %Request{} = request) do
      send(test_pid, {:routed, request})
      result
    end
  end

  @new_fields [:router, :result_policy, :runtime_actions]

  defp old_fields(plan), do: Map.drop(plan, @new_fields)

  defp comparable({:error, %{stacktrace: _} = error}), do: {:error, %{error | stacktrace: nil}}
  defp comparable(result), do: result

  defp router(result), do: %SendingRouter{result: result, test_pid: self()}

  defp legacy_resolve(model_input, messages, opts) do
    if ReqLLM.Router.implementation?(model_input) do
      with {:ok, request, request_opts} <- Request.build(messages, opts),
           {:ok, model} <- ReqLLM.Router.resolve(model_input, request) do
        {:ok, model, request.context, request_opts}
      end
    else
      with {:ok, model} <- ReqLLM.model(model_input) do
        {:ok, model, messages, opts}
      end
    end
  end

  describe "Input.resolve/4 with a direct model" do
    test "resolves the model and keeps the input and options unchanged" do
      opts = [temperature: 0.2, routing_context: %{tier: :fast}]

      assert {:ok, %Input{} = input} =
               Input.resolve("openai:gpt-4o-mini", :chat, "Hello", opts)

      assert input.operation == :chat
      assert input.model == ReqLLM.model!("openai:gpt-4o-mini")
      assert input.input == "Hello"
      assert input.options == opts
      assert input.router == nil

      assert {:ok, input.model, input.input, input.options} ==
               legacy_resolve("openai:gpt-4o-mini", "Hello", opts)
    end

    test "resolves every execution operation without a router" do
      for operation <- ModelOperation.execution_operations() do
        assert {:ok, %Input{operation: ^operation, router: nil}} =
                 Input.resolve("openai:gpt-4o-mini", operation, "input", [])
      end
    end

    test "model errors pass through unchanged" do
      assert Input.resolve("openai", :chat, "Hello", []) == ReqLLM.model("openai")

      assert comparable(Input.resolve({:not_a_provider, "x", []}, :chat, "Hello", [])) ==
               comparable(ReqLLM.model({:not_a_provider, "x", []}))
    end

    test "rejects an operation without a descriptor" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               Input.resolve("openai:gpt-4o-mini", :translate, "Hello", [])

      assert Exception.message(error) =~ "unsupported request-plan operation: :translate"
    end
  end

  describe "Input.resolve/4 with a Router" do
    test "routes chat and object inputs like the generation boundary" do
      model = ReqLLM.model!("openai:gpt-4o-mini")
      router = router({:ok, model})
      opts = [system_prompt: "Be brief", routing_context: %{tier: :fast}, temperature: 0.1]

      for operation <- [:chat, :object] do
        assert {:ok, %Input{} = input} = Input.resolve(router, operation, "Hello", opts)

        assert_receive {:routed, %Request{routing_context: %{tier: :fast}} = request}

        assert input.operation == operation
        assert input.model == model
        assert input.router == router
        assert input.input == request.context
        assert %ReqLLM.Context{} = input.input
        assert Enum.map(input.input.messages, & &1.role) == [:system, :user]
        refute Keyword.has_key?(input.options, :routing_context)

        assert {:ok, input.model, input.input, input.options} ==
                 legacy_resolve(router, "Hello", opts)

        assert_receive {:routed, _request}
      end
    end

    test "Router errors plan to the same errors as the generation boundary" do
      cases = [
        {router({:error, :atom_reason}), "Hello", []},
        {router({:error, {:tuple, 1}}), "Hello", []},
        {router({:error, %RuntimeError{message: "router failure"}}), "Hello", []},
        {router(:nope), "Hello", []},
        {router({:ok, "openai:gpt-4o-mini"}), "Hello", []},
        {router({:ok, %{provider: :openai}}), "Hello", []},
        {router({:error, :unused}), "Hello", [routing_context: [:not, :a, :map]]},
        {router({:error, :unused}), 42, []}
      ]

      for {router, prompt, opts} <- cases, operation <- [:chat, :object] do
        assert {:error, _reason} = expected = legacy_resolve(router, prompt, opts)
        assert comparable(Input.resolve(router, operation, prompt, opts)) == comparable(expected)
      end
    end

    test "keeps the specific Router error values" do
      assert {:error,
              %ReqLLM.Error.Validation.Error{
                tag: :invalid_routing_context,
                context: [value: [:not, :a, :map]]
              }} =
               Input.resolve(router({:error, :unused}), :chat, "Hello",
                 routing_context: [:not, :a, :map]
               )

      refute_received {:routed, _request}

      assert {:error, :invalid_prompt} =
               Input.resolve(router({:error, :unused}), :chat, 42, [])

      refute_received {:routed, _request}

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :invalid_router_result}} =
               Input.resolve(router(:nope), :chat, "Hello", [])
    end

    test "other operations do not accept a Router, as model/1 does not" do
      router = router({:ok, ReqLLM.model!("openai:gpt-4o-mini")})

      assert_raise KeyError, fn -> ReqLLM.model(router) end

      for operation <- ModelOperation.execution_operations() -- [:chat, :object] do
        assert_raise KeyError, fn -> Input.resolve(router, operation, "input", []) end
      end

      refute_received {:routed, _request}
    end
  end

  describe "from_input/3 equals the existing constructors for a direct model" do
    test "buffered plans equal from_resolved/5 field by field" do
      models = [
        {"openai:gpt-4o-mini", ReqLLM.Providers.OpenAI},
        {"openai:chat-latest", ReqLLM.Providers.OpenAI},
        {"anthropic:claude-sonnet-4-5-20250929", ReqLLM.Providers.Anthropic},
        {"groq:llama-3.3-70b-versatile", ReqLLM.Providers.Groq}
      ]

      opts = [temperature: 0.2, max_tokens: 10, provider_options: [foo: 1]]

      for {spec, provider_module} <- models,
          operation <- ModelOperation.execution_operations() do
        {:ok, input} = Input.resolve(spec, operation, "input", opts)

        assert {:ok, old} =
                 RequestPlan.from_resolved(input.model, operation, provider_module, opts, :req)

        assert {:ok, new} = RequestPlan.from_input(input, provider_module, :req)

        assert old_fields(new) == old_fields(old)
        assert old.router == nil
        assert old.result_policy == nil
        assert old.runtime_actions == []
      end
    end

    test "stream plans equal from_stream/4 and from_resolved_stream/5" do
      {:ok, input} = Input.resolve("openai:gpt-4o-mini", :chat, "input", stream: true)
      provider_module = ReqLLM.Providers.OpenAI

      assert {:ok, old} =
               RequestPlan.from_stream(input.model, :chat, provider_module, input.options)

      assert {:ok, new} = RequestPlan.from_input(input, provider_module, :stream)
      assert old_fields(new) == old_fields(old)

      for transport <- [:finch, :websocket, :in_process] do
        assert {:ok, old} =
                 RequestPlan.from_resolved_stream(
                   input.model,
                   :chat,
                   provider_module,
                   input.options,
                   transport
                 )

        assert {:ok, new} = RequestPlan.from_input(input, provider_module, transport)
        assert old_fields(new) == old_fields(old)
      end
    end

    test "constructor errors are unchanged" do
      model = LLMDB.Model.new!(%{provider: :openai, id: "x", extra: %{wire: %{protocol: "bad"}}})
      input = %Input{operation: :chat, model: model, input: "input", options: []}

      assert {:error, _} = new = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :req)

      assert comparable(new) ==
               comparable(
                 RequestPlan.from_resolved(model, :chat, ReqLLM.Providers.OpenAI, [], :req)
               )

      assert {:error, _} = new = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :bogus)

      assert comparable(new) ==
               comparable(
                 RequestPlan.from_resolved_stream(
                   model,
                   :chat,
                   ReqLLM.Providers.OpenAI,
                   [],
                   :bogus
                 )
               )

      assert {:error, _} =
               new =
               RequestPlan.from_input(
                 %{input | operation: :translate},
                 ReqLLM.Providers.OpenAI,
                 :req
               )

      assert comparable(new) ==
               comparable(
                 RequestPlan.from_resolved(model, :translate, ReqLLM.Providers.OpenAI, [], :req)
               )
    end
  end

  describe "from_input/3 with a Router" do
    test "plans the routed model and records the router" do
      routed_model =
        LLMDB.Model.new!(%{
          provider: :openai,
          id: "x-custom",
          provider_model_id: "wire-id",
          extra: %{wire: %{protocol: "openai_chat"}}
        })

      router = router({:ok, routed_model})

      assert {:ok, input} =
               Input.resolve(router, :chat, "Hello", routing_context: %{tenant: "acme"})

      assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :req)

      assert plan.model == routed_model
      assert plan.router == router
      assert plan.surface == :openai_chat_completions
      assert plan.api_module == ReqLLM.Providers.OpenAI.ChatAPI
      assert plan.transport == :req
      assert plan.options == []
      assert plan.result_policy == {ReqLLM.Generation, :response}
      assert plan.runtime_actions == [:prepare_execute, :stream]

      assert {:ok, direct} =
               RequestPlan.from_resolved(routed_model, :chat, ReqLLM.Providers.OpenAI, [], :req)

      assert old_fields(plan) == old_fields(direct)
    end
  end

  describe "from_input/3 result policy and runtime actions" do
    test "come from the operation descriptor for every execution operation" do
      for descriptor <- ModelOperation.descriptors() do
        operation = descriptor.operation
        {:ok, input} = Input.resolve("openai:gpt-4o-mini", operation, "input", [])

        assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :req)
        assert plan.operation == operation
        assert plan.result_policy == {descriptor.result_owner, descriptor.result_policy}
        assert plan.result_policy == ModelOperation.result_policy(operation)
        assert plan.runtime_actions == descriptor.runtime_actions
        assert plan.runtime_actions == ModelOperation.runtime_actions(operation)

        case descriptor.stream_result_policy do
          nil ->
            assert ModelOperation.stream_result_policy(operation) == nil

            assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
                     RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch)

            assert Exception.message(error) =~ "#{inspect(operation)} cannot stream"

          stream_policy ->
            assert {:ok, stream_plan} =
                     RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch)

            assert stream_plan.result_policy == {descriptor.result_owner, stream_policy}
            assert stream_plan.runtime_actions == descriptor.runtime_actions
        end
      end
    end

    test "covers all fourteen execution operations" do
      expected = [
        chat: {ReqLLM.Generation, :response},
        object: {ReqLLM.Generation, :object_response},
        embedding: {ReqLLM.Embedding, :embedding_vectors},
        image: {ReqLLM.Images, :image_response},
        speech: {ReqLLM.Speech, :speech_result},
        transcription: {ReqLLM.Transcription, :transcription_result},
        rerank: {ReqLLM.Rerank, :rerank_response},
        ocr: {ReqLLM.OCR, :ocr_result},
        video: {ReqLLM.Video, :video_task},
        video_query: {ReqLLM.Video, :video_task},
        video_upload: {ReqLLM.Video, :video_file},
        video_retrieve: {ReqLLM.Video, :video_content},
        compact: {ReqLLM.Compaction, :compaction_response},
        evaluate: {ReqLLM.Evaluation, :evaluation_result}
      ]

      assert Keyword.keys(expected) == ModelOperation.execution_operations()

      for {operation, result_policy} <- expected do
        {:ok, input} = Input.resolve("openai:gpt-4o-mini", operation, "input", [])
        assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :req)
        assert plan.result_policy == result_policy
      end
    end
  end
end

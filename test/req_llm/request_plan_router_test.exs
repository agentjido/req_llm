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

  defp comparable({:error, %{stacktrace: _} = error}), do: {:error, %{error | stacktrace: nil}}
  defp comparable(result), do: result

  defp router(result), do: %SendingRouter{result: result, test_pid: self()}

  describe "Input.resolve/4 with a direct model" do
    test "resolves the model and keeps the input and options unchanged" do
      opts = [temperature: 0.2, routing_context: %{tier: :fast}]

      assert {:ok, %Input{} = input} =
               Input.resolve("openai:gpt-4o-mini", :chat, "Hello", opts)

      assert input.operation == :chat
      assert %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"} = input.model
      assert input.model == ReqLLM.model!("openai:gpt-4o-mini")
      assert input.input == "Hello"
      assert input.options == opts
      assert input.router == nil

      assert {:ok, input.model} == ReqLLM.model("openai:gpt-4o-mini")
    end

    test "resolves every execution operation without a router" do
      for operation <- ModelOperation.execution_operations() do
        assert {:ok, %Input{operation: ^operation, router: nil}} =
                 Input.resolve("openai:gpt-4o-mini", operation, "input", [])
      end
    end

    test "model errors pass through unchanged" do
      assert {:error, :invalid_format} = Input.resolve("openai", :chat, "Hello", [])
      assert ReqLLM.model("openai") == {:error, :invalid_format}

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

      assert {:ok, request, request_opts} = Request.build("Hello", opts)
      assert request.routing_context == %{tier: :fast}
      assert %ReqLLM.Context{} = request.context
      assert Enum.map(request.context.messages, & &1.role) == [:system, :user]
      assert request_opts == [system_prompt: "Be brief", temperature: 0.1]

      for operation <- [:chat, :object] do
        assert {:ok, %Input{} = input} = Input.resolve(router, operation, "Hello", opts)
        assert_received {:routed, ^request}
        refute_received {:routed, _}

        assert input.operation == operation
        assert input.model == model
        assert input.router == router
        assert input.input == request.context
        assert input.options == request_opts
      end
    end

    test "Router errors plan to the same errors as the generation boundary" do
      invalid_result =
        ReqLLM.Error.validation_error(
          :invalid_router_result,
          "#{inspect(SendingRouter)}.resolve/2 must return {:ok, %LLMDB.Model{}} or {:error, reason}"
        )

      cases = [
        {{:error, :atom_reason}, :atom_reason},
        {{:error, {:tuple, 1}}, {:tuple, 1}},
        {{:error, %RuntimeError{message: "router failure"}},
         %RuntimeError{message: "router failure"}},
        {:nope, invalid_result},
        {{:ok, "openai:gpt-4o-mini"}, invalid_result},
        {{:ok, %{provider: :openai}}, invalid_result}
      ]

      assert {:ok, request} = Request.new("Hello")

      for {result, reason} <- cases, operation <- [:chat, :object] do
        actual = Input.resolve(router(result), operation, "Hello", [])
        assert comparable(actual) == comparable({:error, reason})
        assert_received {:routed, ^request}
        refute_received {:routed, _}
      end
    end

    test "keeps the specific Router error values" do
      invalid = [:not, :a, :map]

      error =
        ReqLLM.Error.validation_error(:invalid_routing_context, "routing_context must be a map",
          value: invalid
        )

      unused = router({:error, :unused})

      for operation <- [:chat, :object] do
        result = Input.resolve(unused, operation, "Hello", routing_context: invalid)
        assert comparable(result) == comparable({:error, error})
        assert {:error, :invalid_prompt} = Input.resolve(unused, operation, 42, [])
        refute_received {:routed, _}
      end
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

  describe "from_input/4 for a direct model" do
    test "buffered plans keep the resolved input and provider" do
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

        assert {:ok, plan} = RequestPlan.from_input(input, provider_module, :finch)
        assert plan.options == input.options
        assert plan.provider_module == provider_module
        assert plan.mode == :buffered
        assert plan.router == nil
      end
    end

    test "stream plans resolve stream and explicit stream transports consistently" do
      {:ok, input} = Input.resolve("openai:gpt-4o-mini", :chat, "input", stream: true)
      provider_module = ReqLLM.Providers.OpenAI

      assert {:ok, auto} = RequestPlan.from_input(input, provider_module, :stream)
      assert {:ok, finch} = RequestPlan.from_input(input, provider_module, :finch)
      assert auto == finch
      assert auto.mode == :stream

      for transport <- [:finch, :websocket, :in_process] do
        assert {:ok, plan} = RequestPlan.from_input(input, provider_module, transport)

        assert plan.transport == transport
        assert plan.mode == :stream
      end
    end

    test "constructor errors are preserved" do
      model = LLMDB.Model.new!(%{provider: :openai, id: "x", extra: %{wire: %{protocol: "bad"}}})
      input = %Input{operation: :chat, model: model, input: "input", options: []}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch)

      assert parameter == "wire protocol \"bad\" is invalid for provider :openai"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :bogus)

      assert parameter == "unsupported request-plan transport: :bogus"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               RequestPlan.from_input(
                 %{input | operation: :translate},
                 ReqLLM.Providers.OpenAI,
                 :finch
               )

      assert parameter == "unsupported request-plan operation: :translate"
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

      assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch)

      assert plan.model == routed_model
      assert plan.router == router
      assert plan.surface == :openai_chat_completions
      assert plan.api_module == ReqLLM.Providers.OpenAI.ChatAPI
      assert plan.transport == :finch
      assert plan.options == []
      assert plan.mode == :buffered

      direct_input = %Input{operation: :chat, model: routed_model, input: "Hello", options: []}
      assert {:ok, direct} = RequestPlan.from_input(direct_input, ReqLLM.Providers.OpenAI, :finch)

      assert %{plan | router: nil} == direct
    end
  end

  describe "from_input/3 supported modes" do
    test "come from the operation descriptor for every execution operation" do
      for descriptor <- ModelOperation.descriptors() do
        operation = descriptor.operation
        {:ok, input} = Input.resolve("openai:gpt-4o-mini", operation, "input", [])

        assert {:ok, plan} = RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch)
        assert plan.operation == operation
        assert plan.mode == :buffered

        case descriptor.stream? do
          false ->
            assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
                     RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch, stream?: true)

            assert Exception.message(error) =~ "#{inspect(operation)} cannot stream"

          true ->
            assert {:ok, stream_plan} =
                     RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch, stream?: true)

            assert stream_plan.mode == :stream
        end
      end
    end
  end
end

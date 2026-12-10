defmodule ReqLLM.StreamPlanningTest do
  use ExUnit.Case, async: false

  alias ReqLLM.{
    Context,
    ModelOperation,
    RequestPlan,
    StreamChunk,
    Streaming,
    StreamResponse,
    StreamServer
  }

  defmodule InProcessProvider do
    use ReqLLM.Provider,
      id: :stream_planning_in_process,
      default_base_url: "in-process://stream-planning"

    @impl ReqLLM.Provider
    def stream_transport(_model, _opts), do: :in_process

    @impl ReqLLM.Provider
    def attach_in_process_stream(_model, _context, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:in_process_attached, Keyword.get(opts, :operation)})

      terminal = StreamChunk.meta(%{finish_reason: :stop, terminal?: true})

      case Keyword.get(opts, :chunks, :text) do
        :text -> {:ok, [StreamChunk.text("planned"), terminal]}
        :terminal_only -> {:ok, [terminal]}
      end
    end
  end

  defmodule HttpProvider do
    use ReqLLM.Provider,
      id: :stream_planning_http,
      default_base_url: "http://stream-planning.invalid"

    @impl ReqLLM.Provider
    def attach_stream(_model, _context, opts, finch_name) do
      send(
        Keyword.fetch!(opts, :test_pid),
        {:http_attached, Keyword.get(opts, :operation), finch_name}
      )

      {:error, :stop_after_planning}
    end
  end

  @known_operations [:chat, :object, :image]
  @non_stream_operations [:embedding, :speech, :rerank]
  @unknown_operations [:unknown_stream_operation]
  @all_operations @known_operations ++ @non_stream_operations ++ @unknown_operations

  setup do
    {:ok, context} = Context.normalize("Hello")
    {:ok, context: context}
  end

  describe "Streaming.start_stream/4" do
    for operation <- @all_operations do
      test "streams in process with operation #{inspect(operation)}", %{context: context} do
        operation = unquote(operation)

        {chunks, text} =
          if operation in @known_operations, do: {:text, "planned"}, else: {:terminal_only, ""}

        handler_id = {__MODULE__, :start_stream, operation, self()}
        test_pid = self()

        :ok =
          :telemetry.attach(
            handler_id,
            [:req_llm, :request, :start],
            fn _event, _measurements, metadata, _config ->
              send(test_pid, {:telemetry_start, metadata.operation, metadata.transport})
            end,
            nil
          )

        on_exit(fn -> :telemetry.detach(handler_id) end)

        assert {:ok, %StreamResponse{} = response} =
                 Streaming.start_stream(InProcessProvider, in_process_model(), context,
                   operation: operation,
                   chunks: chunks,
                   test_pid: self()
                 )

        assert_receive {:in_process_attached, ^operation}
        assert_receive {:telemetry_start, ^operation, :in_process}
        assert StreamResponse.text(response) == text
        assert StreamResponse.finish_reason(response) == :stop
      end
    end

    test "defaults the operation to :chat", %{context: context} do
      assert {:ok, %StreamResponse{} = response} =
               Streaming.start_stream(InProcessProvider, in_process_model(), context,
                 test_pid: self()
               )

      assert_receive {:in_process_attached, nil}
      assert StreamResponse.text(response) == "planned"
    end

    for operation <- @all_operations do
      test "reaches the HTTP stream callback with operation #{inspect(operation)}", %{
        context: context
      } do
        operation = unquote(operation)

        assert {:error, {:http_streaming_failed, {:provider_build_failed, :stop_after_planning}}} =
                 Streaming.start_stream(HttpProvider, http_model(), context,
                   operation: operation,
                   test_pid: self()
                 )

        assert_receive {:http_attached, ^operation, ReqLLM.Finch}
      end
    end

    test "returns the existing error for non-keyword options", %{context: context} do
      assert_raise FunctionClauseError, fn ->
        Streaming.start_stream(InProcessProvider, in_process_model(), context, %{})
      end
    end
  end

  describe "StreamServer.start_in_process/5" do
    for operation <- @all_operations do
      test "starts the in-process transport with operation #{inspect(operation)}", %{
        context: context
      } do
        operation = unquote(operation)
        server = start_server(InProcessProvider, in_process_model())

        assert {:ok, task_pid, nil, %{}} =
                 StreamServer.start_in_process(
                   server,
                   InProcessProvider,
                   in_process_model(),
                   context,
                   operation: operation,
                   test_pid: self()
                 )

        assert is_pid(task_pid)
        assert_receive {:in_process_attached, ^operation}
      end
    end

    test "rejects non-keyword options", %{context: context} do
      server = start_server(InProcessProvider, in_process_model())

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               StreamServer.start_in_process(
                 server,
                 InProcessProvider,
                 in_process_model(),
                 context,
                 [:not_keyword]
               )

      assert Exception.message(error) =~ "options must be a keyword list"
    end
  end

  describe "StreamServer.start_http/6" do
    for operation <- @all_operations do
      test "reaches the HTTP stream callback with operation #{inspect(operation)}", %{
        context: context
      } do
        operation = unquote(operation)
        server = start_server(HttpProvider, http_model())

        assert {:error, {:provider_build_failed, :stop_after_planning}} =
                 StreamServer.start_http(
                   server,
                   HttpProvider,
                   http_model(),
                   context,
                   [operation: operation, test_pid: self()],
                   :stream_planning_finch
                 )

        assert_receive {:http_attached, ^operation, :stream_planning_finch}
      end
    end

    test "rejects non-keyword options", %{context: context} do
      server = start_server(HttpProvider, http_model())

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               StreamServer.start_http(server, HttpProvider, http_model(), context, [
                 :not_keyword
               ])

      assert Exception.message(error) =~ "options must be a keyword list"
    end
  end

  describe "RequestPlan.from_stream_input/3" do
    for operation <- @all_operations,
        transport <- [:stream, :finch, :websocket, :in_process] do
      test "plans #{inspect(operation)} on #{inspect(transport)} as the existing stream constructor",
           %{context: context} do
        operation = unquote(operation)
        transport = unquote(transport)
        opts = [operation: operation, test_pid: self()]

        input = %RequestPlan.Input{
          operation: operation,
          model: in_process_model(),
          input: context,
          options: opts
        }

        assert {:ok, plan} = RequestPlan.from_stream_input(input, InProcessProvider, transport)
        assert {:ok, legacy} = legacy_stream_plan(operation, opts, transport)

        assert Map.drop(plan, [:result_policy, :runtime_actions]) ==
                 Map.drop(legacy, [:result_policy, :runtime_actions])

        assert legacy.result_policy == nil
        assert legacy.runtime_actions == []
        assert plan.router == nil

        if operation in @known_operations do
          assert plan.result_policy == ModelOperation.stream_result_policy(operation)
          assert plan.runtime_actions == ModelOperation.runtime_actions(operation)
          assert {:ok, ^plan} = RequestPlan.from_input(input, InProcessProvider, transport)
        else
          assert plan == legacy
        end
      end
    end

    test "keeps the existing surface fallback for an OpenAI model with an invalid wire protocol",
         %{context: context} do
      model = %LLMDB.Model{
        provider: :openai,
        id: "gpt-invalid-wire",
        extra: %{wire: %{protocol: "unknown_protocol"}}
      }

      input = %RequestPlan.Input{operation: :chat, model: model, input: context, options: []}

      assert {:ok, plan} = RequestPlan.from_stream_input(input, ReqLLM.Providers.OpenAI, :finch)
      assert plan.surface == :provider
      assert plan.api_module == ReqLLM.Providers.OpenAI
      assert plan.result_policy == ModelOperation.stream_result_policy(:chat)
    end

    test "returns the existing errors for invalid options and transports", %{context: context} do
      input = %RequestPlan.Input{
        operation: :unknown_stream_operation,
        model: in_process_model(),
        input: context,
        options: [:not_keyword]
      }

      for operation <- [:unknown_stream_operation, :embedding, :chat] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
                 RequestPlan.from_stream_input(
                   %{input | operation: operation},
                   InProcessProvider,
                   :finch
                 )

        assert Exception.message(error) =~ "options must be a keyword list, got: [:not_keyword]"
      end

      chat_input = %{input | operation: :chat, options: []}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               RequestPlan.from_stream_input(chat_input, InProcessProvider, :grpc)

      assert Exception.message(error) =~ "unsupported request-plan transport: :grpc"
    end
  end

  defp legacy_stream_plan(operation, opts, :stream),
    do: RequestPlan.from_stream(in_process_model(), operation, InProcessProvider, opts)

  defp legacy_stream_plan(operation, opts, transport),
    do:
      RequestPlan.from_resolved_stream(
        in_process_model(),
        operation,
        InProcessProvider,
        opts,
        transport
      )

  defp start_server(provider, model) do
    {:ok, server} = StreamServer.start_link(provider_mod: provider, model: model)
    server
  end

  defp in_process_model, do: %LLMDB.Model{provider: :stream_planning_in_process, id: "model"}

  defp http_model, do: %LLMDB.Model{provider: :stream_planning_http, id: "model"}
end

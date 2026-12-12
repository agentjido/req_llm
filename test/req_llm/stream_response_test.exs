# Shared test helpers
defmodule ReqLLM.StreamResponseTest.Helpers do
  import ExUnit.Assertions

  alias ReqLLM.{Context, StreamChunk, StreamResponse, StreamResponse.MetadataHandle, ToolCall}

  def create_stream_response(opts \\ []) do
    opts = Map.new(opts)

    defaults = %{
      stream: Stream.cycle([StreamChunk.text("hello")]) |> Stream.take(1),
      cancel: fn -> :ok end,
      model: %LLMDB.Model{provider: :test, id: "test-model"},
      context: Context.new([Context.system("Test")])
    }

    attrs =
      defaults
      |> Map.merge(opts)
      |> Map.put_new_lazy(:metadata_handle, fn ->
        create_metadata_handle(%{
          usage: %{input_tokens: 5, output_tokens: 10},
          finish_reason: :stop
        })
      end)

    struct!(StreamResponse, attrs)
  end

  def create_metadata_handle(data_or_fun) do
    fetch_fun =
      if is_function(data_or_fun, 0) do
        data_or_fun
      else
        fn -> data_or_fun end
      end

    {:ok, handle} = MetadataHandle.start_link(fetch_fun)
    ExUnit.Callbacks.on_exit(fn -> MetadataHandle.stop(handle) end)
    handle
  end

  def pending_metadata do
    parent = self()
    ref = make_ref()

    handle =
      create_metadata_handle(fn ->
        send(parent, {:collecting, ref, self()})

        receive do
          {:finish, metadata} -> metadata
        end
      end)

    assert_receive {:collecting, ^ref, worker}, 1_000
    {handle, worker, Process.monitor(worker)}
  end

  def create_cancel_function(ref \\ make_ref()) do
    fn -> send(self(), {:canceled, ref}) end
  end

  def text_chunks(texts) when is_list(texts) do
    Enum.map(texts, &StreamChunk.text/1)
  end

  def mixed_chunks do
    [
      StreamChunk.text("Hello "),
      StreamChunk.meta(%{tokens: 3}),
      StreamChunk.text("world"),
      StreamChunk.tool_call("test_tool", %{arg: "value"}),
      StreamChunk.text("!")
    ]
  end
end

defmodule ReqLLM.StreamResponseTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  import ReqLLM.StreamResponseTest.Helpers
  import ReqLLM.Test.StreamResponseHelpers, only: [argument_fragment: 2]

  alias ReqLLM.{
    Context,
    Response,
    StreamChunk,
    StreamResponse,
    StreamResponse.MetadataHandle,
    ToolCall
  }

  describe "struct validation and defaults" do
    test "exposes schema metadata" do
      assert %Zoi.Types.Struct{} = StreamResponse.schema()
    end

    test "creates stream response with required fields" do
      context = Context.new([Context.system("Test")])
      model = %LLMDB.Model{provider: :test, id: "test-model"}
      metadata_handle = create_metadata_handle(%{usage: %{tokens: 10}, finish_reason: :stop})
      cancel_fn = create_cancel_function()
      stream = [StreamChunk.text("hello")]

      stream_response =
        create_stream_response(
          context: context,
          model: model,
          metadata_handle: metadata_handle,
          cancel: cancel_fn,
          stream: stream
        )

      assert %StreamResponse{
               context: ^context,
               model: ^model,
               stream: ^stream,
               metadata_handle: ^metadata_handle,
               cancel: ^cancel_fn
             } = stream_response

      assert is_function(stream_response.cancel, 0)
      assert is_pid(stream_response.metadata_handle)
    end

    test "struct enforces required fields" do
      assert_raise ArgumentError, fn -> struct!(StreamResponse, %{}) end

      assert_raise ArgumentError, fn ->
        struct!(StreamResponse, %{stream: [], model: nil})
      end
    end
  end

  describe "tokens/1 filtering" do
    test "filters tokens: simple content chunks" do
      chunks = [StreamChunk.text("Hello"), StreamChunk.text(" world")]
      expected = ["Hello", " world"]

      stream_response =
        create_stream_response(stream: Stream.cycle(chunks) |> Stream.take(length(chunks)))

      actual = StreamResponse.tokens(stream_response) |> Enum.to_list()
      assert actual == expected
    end

    test "filters tokens: mixed content filtering" do
      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.meta(%{tokens: 5}),
        StreamChunk.text(" world"),
        StreamChunk.tool_call("test", %{}),
        StreamChunk.text("!")
      ]

      expected = ["Hello", " world", "!"]

      stream_response =
        create_stream_response(stream: Stream.cycle(chunks) |> Stream.take(length(chunks)))

      actual = StreamResponse.tokens(stream_response) |> Enum.to_list()
      assert actual == expected
    end

    test "filters tokens: no content chunks" do
      chunks = [
        StreamChunk.meta(%{finish_reason: :stop}),
        StreamChunk.tool_call("test", %{arg: "value"})
      ]

      expected = []

      stream_response =
        create_stream_response(stream: Stream.cycle(chunks) |> Stream.take(length(chunks)))

      actual = StreamResponse.tokens(stream_response) |> Enum.to_list()
      assert actual == expected
    end

    test "filters tokens: empty stream" do
      stream_response = create_stream_response(stream: [])

      actual = StreamResponse.tokens(stream_response) |> Enum.to_list()
      assert actual == []
    end

    test "preserves lazy evaluation" do
      # Create infinite stream
      infinite_stream = Stream.repeatedly(fn -> StreamChunk.text("chunk") end)
      stream_response = create_stream_response(stream: infinite_stream)

      # Should only evaluate as many items as we take
      result = StreamResponse.tokens(stream_response) |> Stream.take(3) |> Enum.to_list()
      assert result == ["chunk", "chunk", "chunk"]
    end
  end

  describe "text/1 collection" do
    test "joins all content tokens into single string" do
      chunks = text_chunks(["Hello", " ", "world", "!"])
      stream_response = create_stream_response(stream: chunks)

      assert StreamResponse.text(stream_response) == "Hello world!"
    end

    test "filters out non-content chunks" do
      chunks = mixed_chunks()
      stream_response = create_stream_response(stream: chunks)

      assert StreamResponse.text(stream_response) == "Hello world!"
    end

    test "handles empty stream" do
      stream_response = create_stream_response(stream: [])

      assert StreamResponse.text(stream_response) == ""
    end

    test "handles stream with no content chunks" do
      chunks = [
        StreamChunk.meta(%{finish_reason: :stop}),
        StreamChunk.tool_call("test", %{arg: "value"})
      ]

      stream_response = create_stream_response(stream: chunks)

      assert StreamResponse.text(stream_response) == ""
    end

    test "handles large text efficiently" do
      large_chunks = List.duplicate("chunk ", 10_000)
      chunks = text_chunks(large_chunks)
      stream_response = create_stream_response(stream: chunks)

      result = StreamResponse.text(stream_response)
      assert String.starts_with?(result, "chunk chunk chunk")
      # 10,000 * "chunk " (6 chars each)
      assert String.length(result) == 60_000
    end
  end

  describe "usage/1 metadata extraction" do
    test "awaits task and extracts usage map" do
      usage = %{input_tokens: 15, output_tokens: 25, total_cost: 0.045}
      metadata_handle = create_metadata_handle(%{usage: usage, finish_reason: :stop})

      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.usage(stream_response) == usage
    end

    test "returns nil when usage not available" do
      metadata_handle = create_metadata_handle(%{finish_reason: :stop})
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.usage(stream_response) == nil
    end

    test "returns nil when task returns non-map" do
      metadata_handle = create_metadata_handle("invalid")
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.usage(stream_response) == nil
    end

    test "handles complex usage structures" do
      usage = %{
        input_tokens: 100,
        output_tokens: 50,
        cache_read_tokens: 25,
        breakdown: %{
          prompt: %{tokens: 100, cost: 0.01},
          completion: %{tokens: 50, cost: 0.02}
        },
        total_cost: 0.03
      }

      metadata_handle = create_metadata_handle(%{usage: usage})
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.usage(stream_response) == usage
    end

    test "can be called multiple times safely" do
      usage = %{input_tokens: 5, output_tokens: 10}
      metadata_handle = create_metadata_handle(%{usage: usage})
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.usage(stream_response) == usage
      assert StreamResponse.usage(stream_response) == usage
    end
  end

  describe "finish_reason/1 metadata extraction" do
    # Table-driven tests for finish reason scenarios
    finish_reason_tests = [
      {:stop, :stop},
      {:completed, :stop},
      {:length, :length},
      {:tool_use, :tool_calls},
      {:tool_calls, :tool_calls},
      {:end_turn, :stop},
      {:max_tokens, :length},
      {:max_output_tokens, :length},
      {:content_filter, :content_filter},
      {:error, :error},
      {:cancelled, :cancelled},
      {:incomplete, :incomplete},
      {"stop", :stop},
      {"completed", :stop},
      {"length", :length},
      {"tool_calls", :tool_calls},
      {"tool_use", :tool_calls},
      {"max_tokens", :length},
      {"max_output_tokens", :length},
      {"content_filter", :content_filter},
      {"end_turn", :stop},
      {"error", :error},
      {"cancelled", :cancelled},
      {"incomplete", :incomplete},
      {"not_real_reason", :unknown}
    ]

    for {input, expected} <- finish_reason_tests do
      test "extracts finish_reason: #{inspect(input)} -> #{inspect(expected)}" do
        metadata_handle = create_metadata_handle(%{finish_reason: unquote(input)})
        stream_response = create_stream_response(metadata_handle: metadata_handle)

        assert StreamResponse.finish_reason(stream_response) == unquote(expected)
      end
    end

    test "returns nil when finish_reason not available" do
      metadata_handle = create_metadata_handle(%{usage: %{tokens: 10}})
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.finish_reason(stream_response) == nil
    end

    test "returns nil when task returns non-map" do
      metadata_handle = create_metadata_handle(nil)
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.finish_reason(stream_response) == nil
    end

    test "can be called multiple times safely" do
      metadata_handle = create_metadata_handle(%{finish_reason: :stop})
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.finish_reason(stream_response) == :stop
      assert StreamResponse.finish_reason(stream_response) == :stop
    end
  end

  describe "tool call helpers" do
    test "filters tool call chunks from the stream" do
      chunks = [
        StreamChunk.text("hello"),
        StreamChunk.tool_call("search", %{query: "weather"})
      ]

      stream_response = create_stream_response(stream: chunks)

      assert [
               %ReqLLM.StreamChunk{
                 type: :tool_call,
                 name: "search",
                 arguments: %{query: "weather"}
               }
             ] = StreamResponse.tool_calls(stream_response) |> Enum.to_list()
    end

    test "extracts summarized tool calls" do
      chunks = [
        StreamChunk.tool_call("search", %{query: "weather"}, %{id: "call_123"}),
        StreamChunk.meta(%{finish_reason: :tool_use})
      ]

      stream_response = create_stream_response(stream: chunks)

      assert [%{id: "call_123", name: "search", arguments: %{query: "weather"}}] =
               StreamResponse.extract_tool_calls(stream_response)
    end
  end

  describe "to_response/1 backward compatibility" do
    test "converts simple streaming response to legacy Response" do
      chunks = text_chunks(["Hello", " world!"])
      usage = %{input_tokens: 8, output_tokens: 12, total_cost: 0.024}
      metadata_handle = create_metadata_handle(%{usage: usage, finish_reason: :stop})

      stream_response =
        create_stream_response(
          stream: chunks,
          metadata_handle: metadata_handle
        )

      {:ok, response} = StreamResponse.to_response(stream_response)

      refute Process.alive?(metadata_handle)

      # Verify Response struct structure
      assert %Response{} = response
      assert response.stream? == false
      assert response.stream == nil

      # Usage may have normalized fields added (reasoning_tokens, cached_tokens)
      assert response.usage.input_tokens == 8
      assert response.usage.output_tokens == 12
      assert response.usage.total_cost == 0.024
      assert response.finish_reason == :stop
      assert response.model == "test-model"
      assert response.error == nil

      # Verify message content
      assert response.message.role == :assistant
      assert Response.text(response) == "Hello world!"
      assert response.message.tool_calls == nil
    end

    test "handles tool calls in stream" do
      chunks = [
        StreamChunk.text("I'll help you with that."),
        StreamChunk.tool_call("get_weather", %{city: "NYC"}, %{tool_call_id: "call-123"}),
        StreamChunk.tool_call("calculate", %{expr: "2+2"}, %{tool_call_id: "call-456"})
      ]

      metadata_handle = create_metadata_handle(%{finish_reason: :tool_use})

      stream_response =
        create_stream_response(
          stream: chunks,
          metadata_handle: metadata_handle
        )

      {:ok, response} = StreamResponse.to_response(stream_response)

      # Verify message content
      assert Response.text(response) == "I'll help you with that."

      tool_calls = Response.tool_calls(response)
      assert length(tool_calls) == 2
      assert Enum.find(tool_calls, &ToolCall.matches_name?(&1, "get_weather"))
      assert Enum.find(tool_calls, &ToolCall.matches_name?(&1, "calculate"))
    end

    test "handles empty stream" do
      stream_response =
        create_stream_response(
          stream: [],
          metadata_handle: create_metadata_handle(%{finish_reason: :stop})
        )

      {:ok, response} = StreamResponse.to_response(stream_response)

      assert Response.text(response) == ""
      assert response.message.content == []
    end

    test "handles stream without text content" do
      chunks = [
        StreamChunk.meta(%{tokens: 5}),
        StreamChunk.tool_call("test", %{arg: "value"})
      ]

      stream_response =
        create_stream_response(
          stream: chunks,
          metadata_handle: create_metadata_handle(%{finish_reason: :tool_use})
        )

      {:ok, response} = StreamResponse.to_response(stream_response)

      assert Response.text(response) == ""
      assert length(Response.tool_calls(response)) == 1
    end

    test "preserves context advancement and model information" do
      original_context =
        Context.new([
          Context.system("You are helpful"),
          Context.user("Hello!")
        ])

      {:ok, original_model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")

      stream_response =
        create_stream_response(
          context: original_context,
          model: original_model,
          stream: [StreamChunk.text("Hi there!")]
        )

      {:ok, response} = StreamResponse.to_response(stream_response)

      assert response.context == Context.append(original_context, response.message)
      assert response.model == "claude-sonnet-4-5-20250929"
    end

    test "handles stream enumeration errors" do
      # Create stream that will fail during enumeration
      error_stream =
        Stream.map([StreamChunk.text("Hello")], fn chunk ->
          if chunk.text == "Hello" do
            raise "Stream processing failed"
          end

          chunk
        end)

      stream_response =
        create_stream_response(
          stream: error_stream,
          metadata_handle: create_metadata_handle(%{finish_reason: :stop})
        )

      metadata_handle = stream_response.metadata_handle

      # Enum.to_list will raise, which to_response should catch
      result = StreamResponse.to_response(stream_response)

      assert {:error, %RuntimeError{message: "Stream processing failed"}} = result
      refute Process.alive?(metadata_handle)
    end

    test "generates unique response IDs" do
      stream_response1 = create_stream_response(stream: [StreamChunk.text("test1")])
      stream_response2 = create_stream_response(stream: [StreamChunk.text("test2")])

      {:ok, response1} = StreamResponse.to_response(stream_response1)
      {:ok, response2} = StreamResponse.to_response(stream_response2)

      assert response1.id != response2.id
      assert String.starts_with?(response1.id, "resp_")
      assert String.starts_with?(response2.id, "resp_")
    end
  end

  describe "close/1 lifecycle" do
    test "stops pending metadata collection and is idempotent" do
      {metadata_handle, worker, monitor} = pending_metadata()

      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert :ok = StreamResponse.close(stream_response)
      refute Process.alive?(metadata_handle)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
      assert :ok = StreamResponse.close(stream_response)
    end

    test "preserves reusable metadata until explicitly closed" do
      usage = %{input_tokens: 5, output_tokens: 10}
      metadata_handle = create_metadata_handle(%{usage: usage, finish_reason: :stop})
      stream_response = create_stream_response(metadata_handle: metadata_handle)

      assert StreamResponse.usage(stream_response) == usage
      assert StreamResponse.finish_reason(stream_response) == :stop
      assert Process.alive?(metadata_handle)
      assert :ok = StreamResponse.close(stream_response)
      refute Process.alive?(metadata_handle)
    end
  end

  describe "MetadataHandle lifecycle" do
    test "a timed out reader can still retrieve the cached result" do
      {handle, worker, monitor} = pending_metadata()
      assert {:timeout, _} = catch_exit(MetadataHandle.await(handle, 0))
      send(worker, {:finish, %{finish_reason: :stop}})

      assert MetadataHandle.await(handle, 1_000) == %{finish_reason: :stop}
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
      assert MetadataHandle.await(handle, 1_000) == %{finish_reason: :stop}
      assert :ok = MetadataHandle.stop(handle)
    end

    test "a failed collector logs the error and caches an empty map" do
      for {fetch, expected, detail} <- [
            {fn -> raise "test metadata failure" end, "Metadata collection failed",
             "test metadata failure"},
            {fn -> exit(:collector_stopped) end, "Metadata collection exited",
             "collector_stopped"}
          ] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            handle = create_metadata_handle(fetch)
            assert MetadataHandle.await(handle, 1_000) == %{}
            assert MetadataHandle.await(handle, 1_000) == %{}
            assert :ok = MetadataHandle.stop(handle)
          end)

        assert log =~ expected
        assert log =~ detail
      end
    end

    test "stop/1 terminates an in-progress collector" do
      {metadata_handle, worker, monitor} = pending_metadata()

      assert :ok = MetadataHandle.stop(metadata_handle)
      refute Process.alive?(metadata_handle)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
      assert :ok = MetadataHandle.stop(metadata_handle)
    end

    test "stop/1 is safe for concurrent callers" do
      {metadata_handle, worker, monitor} = pending_metadata()

      parent = self()

      callers =
        for _ <- 1..100 do
          Task.async(fn ->
            send(parent, {:ready, self()})

            receive do
              :stop -> MetadataHandle.stop(metadata_handle)
            end
          end)
        end

      caller_pids = Enum.map(callers, & &1.pid)
      Enum.each(caller_pids, fn caller_pid -> assert_receive {:ready, ^caller_pid} end)
      Enum.each(caller_pids, &send(&1, :stop))

      assert Task.await_many(callers) == List.duplicate(:ok, 100)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
      refute Process.alive?(metadata_handle)
    end
  end

  describe "cancel function handling" do
    test "cancel function is called when invoked" do
      ref = make_ref()
      cancel_fn = create_cancel_function(ref)

      stream_response = create_stream_response(cancel: cancel_fn)

      stream_response.cancel.()

      assert_received {:canceled, ^ref}
    end

    test "cancel function can be arbitrary logic" do
      {:ok, agent} = Agent.start_link(fn -> :running end)

      cancel_fn = fn ->
        Agent.update(agent, fn _ -> :canceled end)
        :ok
      end

      stream_response = create_stream_response(cancel: cancel_fn)

      assert Agent.get(agent, & &1) == :running

      stream_response.cancel.()

      assert Agent.get(agent, & &1) == :canceled
    end
  end

  describe "process_stream/2 real-time callbacks" do
    test "calls on_result callback immediately for content chunks" do
      chunks = text_chunks(["Hello", " ", "world"])
      stream_response = create_stream_response(stream: chunks)

      # Collect results via message passing
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # Verify callbacks were called in order
      assert_received {:content, "Hello"}
      assert_received {:content, " "}
      assert_received {:content, "world"}

      # Verify response contains accumulated text
      assert Response.text(response) == "Hello world"
      assert %Response{} = response
    end

    test "calls on_thinking callback immediately for thinking chunks" do
      chunks = [
        StreamChunk.thinking("Let me think..."),
        StreamChunk.thinking(" about this"),
        StreamChunk.text("The answer is 42")
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_thinking: fn text -> send(parent, {:thinking, text}) end,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # Verify thinking callbacks fired
      assert_received {:thinking, "Let me think..."}
      assert_received {:thinking, " about this"}
      assert_received {:content, "The answer is 42"}

      # Verify response contains both thinking and text
      assert Response.text(response) == "The answer is 42"
      # Check that thinking content is in message
      thinking_parts = Enum.filter(response.message.content, &(&1.type == :thinking))
      assert length(thinking_parts) == 1
      assert hd(thinking_parts).text == "Let me think... about this"
    end

    test "reconstructs tool calls with fragmented arguments in response" do
      chunks = [
        StreamChunk.text("I'll help with that."),
        StreamChunk.tool_call("get_weather", %{city: "NYC"}, %{
          id: "call-123",
          index: 0
        }),
        StreamChunk.tool_call("calculator", %{}, %{
          id: "call-456",
          index: 1
        }),
        # Simulate fragmented arguments
        argument_fragment(1, ~s({"operation":"add",)),
        argument_fragment(1, ~s("operands":[2,2]}))
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # Content callback fires immediately
      assert_received {:content, "I'll help with that."}

      # Verify response contains reconstructed tool calls
      assert Response.text(response) == "I'll help with that."
      assert length(Response.tool_calls(response)) == 2

      weather_tool =
        Enum.find(Response.tool_calls(response), fn
          %ReqLLM.ToolCall{function: %{name: "get_weather"}} -> true
          _ -> false
        end)

      assert %ReqLLM.ToolCall{id: "call-123", function: %{arguments: weather_args}} = weather_tool
      assert Jason.decode!(weather_args) == %{"city" => "NYC"}

      calc_tool =
        Enum.find(Response.tool_calls(response), fn
          %ReqLLM.ToolCall{function: %{name: "calculator"}} -> true
          _ -> false
        end)

      assert %ReqLLM.ToolCall{id: "call-456", function: %{arguments: calc_args}} = calc_tool
      assert Jason.decode!(calc_args) == %{"operation" => "add", "operands" => [2, 2]}
    end

    test "handles mixed content, thinking, and tool calls" do
      chunks = [
        StreamChunk.text("Let me help. "),
        StreamChunk.thinking("I need to fetch the weather"),
        StreamChunk.tool_call("get_weather", %{city: "SF"}, %{id: "call-1", index: 0}),
        StreamChunk.text(" The result is ready!")
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end,
          on_thinking: fn text -> send(parent, {:thinking, text}) end
        )

      # Callbacks fire for content and thinking
      assert_received {:content, "Let me help. "}
      assert_received {:thinking, "I need to fetch the weather"}
      assert_received {:content, " The result is ready!"}

      # Verify response has everything including tool calls
      assert Response.text(response) == "Let me help.  The result is ready!"
      assert length(Response.tool_calls(response)) == 1

      assert %ReqLLM.ToolCall{function: %{name: "get_weather", arguments: args_json}} =
               hd(Response.tool_calls(response))

      assert Jason.decode!(args_json) == %{"city" => "SF"}
    end

    test "handles empty stream gracefully" do
      stream_response = create_stream_response(stream: [])
      parent = self()

      # Should complete without errors and no callbacks
      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end,
          on_thinking: fn text -> send(parent, {:thinking, text}) end
        )

      refute_received _
      assert Response.text(response) == ""
      assert response.message.tool_calls == nil
    end

    test "works with no callbacks provided" do
      chunks = text_chunks(["Hello", " world"])
      stream_response = create_stream_response(stream: chunks)

      # Should complete without errors even with no callbacks
      {:ok, response} = StreamResponse.process_stream(stream_response)

      assert Response.text(response) == "Hello world"
    end

    test "works with only some callbacks provided" do
      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.thinking("Processing..."),
        StreamChunk.tool_call("test", %{}, %{id: "call-1", index: 0})
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      # Only provide on_result callback
      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # Only content callback should fire
      assert_received {:content, "Hello"}
      refute_received {:thinking, _}

      # But response should still have everything
      assert Response.text(response) == "Hello"
      assert length(Response.tool_calls(response)) == 1
    end

    test "calls on_tool_call callback immediately for tool_call chunks" do
      chunks = [
        StreamChunk.text("Let me help."),
        StreamChunk.tool_call("get_weather", %{city: "NYC"}, %{id: "call-1", index: 0}),
        StreamChunk.tool_call("calculator", %{expr: "2+2"}, %{id: "call-2", index: 1})
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end,
          on_tool_call: fn chunk -> send(parent, {:tool_call, chunk}) end
        )

      # Content callback fires
      assert_received {:content, "Let me help."}

      # Tool call callbacks fire with the full StreamChunk
      assert_received {:tool_call, %StreamChunk{type: :tool_call, name: "get_weather"}}
      assert_received {:tool_call, %StreamChunk{type: :tool_call, name: "calculator"}}

      # Response still has the tool calls
      assert length(Response.tool_calls(response)) == 2
    end

    test "calls on_chunk callback for every chunk including meta chunks" do
      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.thinking("Let me think"),
        StreamChunk.tool_call("search", %{}, %{id: "call-1", index: 0}),
        argument_fragment(0, ~s({"q":"test"}))
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_chunk: fn chunk -> send(parent, {:chunk, chunk}) end
        )

      assert_receive {:chunk, %StreamChunk{type: :content, text: "Hello"}}
      assert_receive {:chunk, %StreamChunk{type: :thinking, text: "Let me think"}}
      assert_receive {:chunk, %StreamChunk{type: :tool_call, name: "search"}}

      assert_receive {:chunk,
                      %StreamChunk{
                        type: :meta,
                        metadata: %{tool_call_args: %{index: 0, fragment: "{\"q\":\"test\"}"}}
                      }}

      assert Response.text(response) == "Hello"
      assert length(Response.tool_calls(response)) == 1
    end

    test "calls on_meta callback only for meta chunks" do
      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.meta(%{usage: %{input_tokens: 1}}),
        StreamChunk.thinking("Thinking"),
        StreamChunk.meta(%{keepalive?: true, provider_event: :ping})
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_meta: fn chunk -> send(parent, {:meta, chunk}) end
        )

      assert_receive {:meta, %StreamChunk{type: :meta, metadata: %{usage: %{input_tokens: 1}}}}

      assert_receive {:meta,
                      %StreamChunk{
                        type: :meta,
                        metadata: %{keepalive?: true, provider_event: :ping}
                      }}

      refute_received {:meta, %StreamChunk{type: :content}}
      refute_received {:meta, %StreamChunk{type: :thinking}}
      assert Response.text(response) == "Hello"
    end

    test "on_tool_call callback not invoked when not provided" do
      chunks = [
        StreamChunk.tool_call("test_tool", %{arg: "value"}, %{id: "call-1", index: 0})
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # No tool call callback messages
      refute_received {:tool_call, _}

      # Tool calls still in response
      assert length(Response.tool_calls(response)) == 1
    end

    test "handles tool calls with no argument fragments" do
      chunks = [
        StreamChunk.tool_call("simple_tool", %{arg: "value"}, %{id: "call-1", index: 0})
      ]

      stream_response = create_stream_response(stream: chunks)

      {:ok, response} = StreamResponse.process_stream(stream_response)

      # Response should have the tool call with original arguments
      assert length(Response.tool_calls(response)) == 1

      assert %ReqLLM.ToolCall{
               id: "call-1",
               function: %{name: "simple_tool", arguments: args_json}
             } = hd(Response.tool_calls(response))

      assert Jason.decode!(args_json) == %{"arg" => "value"}
    end

    test "handles invalid JSON in argument fragments gracefully" do
      chunks = [
        StreamChunk.tool_call("broken_tool", %{}, %{id: "call-1", index: 0}),
        argument_fragment(0, "{invalid json}"),
        argument_fragment(0, " more invalid}")
      ]

      stream_response = create_stream_response(stream: chunks)

      {:ok, response} = StreamResponse.process_stream(stream_response)

      # Should fall back to empty arguments on invalid JSON
      assert length(Response.tool_calls(response)) == 1
      tool_call = hd(Response.tool_calls(response))

      assert %ReqLLM.ToolCall{
               id: "call-1",
               function: %{name: "broken_tool", arguments: args_json}
             } =
               tool_call

      assert Jason.decode!(args_json) == %{}
    end

    test "handles multiple tool calls with different fragments" do
      chunks = [
        StreamChunk.tool_call("tool1", %{}, %{id: "call-1", index: 0}),
        StreamChunk.tool_call("tool2", %{}, %{id: "call-2", index: 1}),
        argument_fragment(0, "{\"key\":"),
        argument_fragment(0, "\"value1\"}"),
        argument_fragment(1, "{\"key\":"),
        argument_fragment(1, "\"value2\"}")
      ]

      stream_response = create_stream_response(stream: chunks)

      {:ok, response} = StreamResponse.process_stream(stream_response)

      assert [
               %ToolCall{id: "call-1", function: %{name: "tool1", arguments: args1}},
               %ToolCall{id: "call-2", function: %{name: "tool2", arguments: args2}}
             ] = Response.tool_calls(response)

      assert Jason.decode!(args1) == %{"key" => "value1"}
      assert Jason.decode!(args2) == %{"key" => "value2"}
    end

    test "processes stream only once (no double consumption)" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      chunks =
        Stream.map(text_chunks(["a", "b", "c"]), fn chunk ->
          Agent.update(counter, &(&1 + 1))
          chunk
        end)

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # Stream should be consumed exactly once (3 chunks)
      assert Agent.get(counter, & &1) == 3
      assert_received {:content, "a"}
      assert_received {:content, "b"}
      assert_received {:content, "c"}

      # Response should have accumulated text
      assert Response.text(response) == "abc"
    end

    test "returns {:ok, response} after completing all processing" do
      chunks = [
        StreamChunk.text("Hello"),
        StreamChunk.thinking("thinking"),
        StreamChunk.tool_call("test", %{}, %{id: "call-1", index: 0})
      ]

      stream_response = create_stream_response(stream: chunks)

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn _ -> :ok end,
          on_thinking: fn _ -> :ok end
        )

      assert %Response{} = response
      assert Response.text(response) == "Hello"
      assert length(Response.tool_calls(response)) == 1
    end

    test "handles nil text in chunks gracefully" do
      # Create chunks with nil text (though this shouldn't happen in practice)
      chunks = [
        %StreamChunk{type: :content, text: nil, metadata: %{}},
        StreamChunk.text("actual text")
      ]

      stream_response = create_stream_response(stream: chunks)
      parent = self()

      {:ok, response} =
        StreamResponse.process_stream(stream_response,
          on_result: fn text -> send(parent, {:content, text}) end
        )

      # Should only receive callback for non-nil text
      assert_received {:content, "actual text"}
      refute_received {:content, nil}

      # Response should have the actual text
      assert Response.text(response) == "actual text"
    end

    test "response context includes assistant message" do
      user_context = Context.new([Context.user("Hello, how are you?")])

      stream_response =
        create_stream_response(
          stream: text_chunks(["Doing well!"]),
          context: user_context
        )

      {:ok, response} = StreamResponse.process_stream(stream_response)

      assert response.context == Context.append(user_context, response.message)
    end

    test "preserves tool call order" do
      chunks = [
        StreamChunk.tool_call("first", %{}, %{id: "call-1", index: 0}),
        StreamChunk.tool_call("second", %{}, %{id: "call-2", index: 1}),
        StreamChunk.tool_call("third", %{}, %{id: "call-3", index: 2})
      ]

      stream_response = create_stream_response(stream: chunks)

      {:ok, response} = StreamResponse.process_stream(stream_response)

      # Response should preserve tool call order
      tool_names =
        Enum.map(Response.tool_calls(response), fn %ReqLLM.ToolCall{function: %{name: name}} ->
          name
        end)

      assert tool_names == ["first", "second", "third"]
    end

    test "response contains metadata from metadata_handle" do
      chunks = text_chunks(["test"])
      usage = %{input_tokens: 10, output_tokens: 20, total_cost: 0.03}
      metadata_handle = create_metadata_handle(%{usage: usage, finish_reason: :stop})

      stream_response = create_stream_response(stream: chunks, metadata_handle: metadata_handle)

      {:ok, response} = StreamResponse.process_stream(stream_response)

      assert response.usage.input_tokens == 10
      assert response.usage.output_tokens == 20
      assert response.finish_reason == :stop
    end

    test "returns {:error, reason} when metadata contains an error" do
      chunks = text_chunks(["partial content"])
      error = ReqLLM.Error.API.Request.exception(reason: "Invalid API key", status: 401)
      metadata_handle = create_metadata_handle(%{error: error})

      stream_response = create_stream_response(stream: chunks, metadata_handle: metadata_handle)

      result = StreamResponse.process_stream(stream_response)

      assert {:error, ^error} = result
      refute Process.alive?(metadata_handle)
    end

    test "returns {:error, reason} when stream encounters a transport error" do
      # Simulate a stream that produces some chunks then hits a transport error.
      # We use Stream.resource to mimic what create_lazy_stream does when
      # StreamServer.next returns {:error, reason}.
      error_stream =
        Stream.resource(
          fn -> 0 end,
          fn
            0 ->
              {[StreamChunk.text("partial")], 1}

            1 ->
              raise %ReqLLM.Error.API.Stream{
                reason: "Stream failed: %Mint.TransportError{reason: :closed}",
                cause: %Mint.TransportError{reason: :closed}
              }
          end,
          fn _ -> :ok end
        )

      stream_response = create_stream_response(stream: error_stream)

      result = StreamResponse.process_stream(stream_response)

      assert {:error, %ReqLLM.Error.API.Stream{cause: %Mint.TransportError{reason: :closed}}} =
               result

      refute Process.alive?(stream_response.metadata_handle)
    end

    test "releases metadata handles after repeated materialization" do
      handles =
        for _ <- 1..100 do
          stream_response = create_stream_response(stream: [StreamChunk.text("complete")])

          assert {:ok, %Response{}} = StreamResponse.process_stream(stream_response)
          stream_response.metadata_handle
        end

      assert Enum.all?(handles, &(not Process.alive?(&1)))
    end
  end

  describe "integration and edge cases" do
    test "handles concurrent stream consumption and metadata collection" do
      chunks = text_chunks(Enum.map(1..100, &"chunk #{&1} "))

      {handle, worker, monitor} = pending_metadata()
      response = create_stream_response(stream: chunks, metadata_handle: handle)

      text = StreamResponse.text(response)
      assert String.starts_with?(text, "chunk 1 chunk 2")
      assert text == Enum.map_join(1..100, &"chunk #{&1} ")
      assert Process.alive?(worker)
      send(worker, {:finish, %{usage: %{tokens: 100}, finish_reason: :stop}})

      assert StreamResponse.usage(response) == %{tokens: 100}
      assert StreamResponse.finish_reason(response) == :stop
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
      assert :ok = StreamResponse.close(response)
    end

    test "property: tokens stream followed by join equals text/1" do
      chunks = text_chunks(["Hello", " ", "world", "!", " How", " are", " you?"])

      stream_response = create_stream_response(stream: chunks)

      # Collect via text/1
      direct_text = StreamResponse.text(stream_response)

      # Collect via tokens/1 stream (need fresh stream_response)
      stream_response2 = create_stream_response(stream: chunks)
      streamed_text = StreamResponse.tokens(stream_response2) |> Enum.join()

      # Property: both methods should produce same result
      assert direct_text == streamed_text
      assert direct_text == "Hello world! How are you?"
    end

    test "preserves stream laziness in tokens/1" do
      # Infinite stream with side effects
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      infinite_chunks =
        Stream.repeatedly(fn ->
          Agent.update(counter, &(&1 + 1))
          StreamChunk.text("chunk")
        end)

      stream_response = create_stream_response(stream: infinite_chunks)

      # Take only 3 items
      result = StreamResponse.tokens(stream_response) |> Stream.take(3) |> Enum.to_list()

      assert result == ["chunk", "chunk", "chunk"]
      # Should have only called the generator 3 times
      assert Agent.get(counter, & &1) == 3
    end
  end

  describe "classify/1" do
    test "classifies stream with tool calls as :tool_calls" do
      chunks = [
        StreamChunk.text("I'll help with that."),
        StreamChunk.tool_call("get_weather", %{}, %{id: "call_123", index: 0}),
        argument_fragment(0, ~s({"city": "NYC"})),
        StreamChunk.meta(%{finish_reason: "tool_calls"})
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :tool_calls
      assert result.text == "I'll help with that."
      assert length(result.tool_calls) == 1
      assert hd(result.tool_calls).name == "get_weather"
      assert hd(result.tool_calls).arguments == %{"city" => "NYC"}
      assert result.finish_reason == :tool_calls
    end

    test "classifies stream without tool calls as :final_answer" do
      chunks = [
        StreamChunk.text("Hello, "),
        StreamChunk.text("how are you?"),
        StreamChunk.meta(%{finish_reason: "stop"})
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :final_answer
      assert result.text == "Hello, how are you?"
      assert result.tool_calls == []
      assert result.finish_reason == :stop
    end

    test "classifies builtin-only stream tool calls as final answers" do
      chunks = [
        StreamChunk.text("I searched the web."),
        StreamChunk.tool_call("web_search_call", %{}, %{id: "ws_1", index: 0, builtin?: true}),
        argument_fragment(0, ~s({"query":"elixir"})),
        StreamChunk.meta(%{finish_reason: "stop"})
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :final_answer
      assert result.text == "I searched the web."

      assert result.tool_calls == [
               %{
                 id: "ws_1",
                 name: "web_search_call",
                 arguments: %{"query" => "elixir"},
                 builtin?: true
               }
             ]

      assert result.finish_reason == :stop
    end

    test "handles multiple parallel tool calls" do
      chunks = [
        StreamChunk.tool_call("get_weather", %{}, %{id: "call_1", index: 0}),
        StreamChunk.tool_call("get_time", %{}, %{id: "call_2", index: 1}),
        argument_fragment(0, ~s({"city":)),
        argument_fragment(1, ~s({"timezone":)),
        argument_fragment(0, ~s( "NYC"})),
        argument_fragment(1, ~s( "UTC"}))
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :tool_calls
      assert length(result.tool_calls) == 2

      weather_call = Enum.find(result.tool_calls, &(&1.name == "get_weather"))
      time_call = Enum.find(result.tool_calls, &(&1.name == "get_time"))

      assert weather_call.arguments == %{"city" => "NYC"}
      assert time_call.arguments == %{"timezone" => "UTC"}
    end

    test "includes thinking content" do
      chunks = [
        StreamChunk.thinking("Let me think about this..."),
        StreamChunk.thinking(" Okay, I understand."),
        StreamChunk.text("Here's my answer."),
        StreamChunk.meta(%{finish_reason: "stop"})
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :final_answer
      assert result.thinking == "Let me think about this... Okay, I understand."
      assert result.text == "Here's my answer."
    end

    test "handles empty stream" do
      stream_response = create_stream_response(stream: [])
      result = StreamResponse.classify(stream_response)

      assert result.type == :final_answer
      assert result.text == ""
      assert result.tool_calls == []
    end

    test "classifies as :tool_calls even without finish_reason if tool calls present" do
      chunks = [
        StreamChunk.tool_call("search", %{}, %{id: "call_1", index: 0}),
        argument_fragment(0, ~s({"q": "test"}))
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :tool_calls
      assert length(result.tool_calls) == 1
    end

    test "handles finish_reason :tool_use (Anthropic style)" do
      chunks = [
        StreamChunk.tool_call("calculator", %{}, %{id: "tc_1", index: 0}),
        argument_fragment(0, "{}"),
        StreamChunk.meta(%{finish_reason: "tool_use"})
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :tool_calls
      assert result.finish_reason == :tool_calls
    end

    test "handles malformed JSON in tool call args gracefully" do
      chunks = [
        StreamChunk.tool_call("broken_tool", %{}, %{id: "call_1", index: 0}),
        argument_fragment(0, "{not valid json"),
        StreamChunk.meta(%{finish_reason: "tool_calls"})
      ]

      stream_response = create_stream_response(stream: chunks)
      result = StreamResponse.classify(stream_response)

      assert result.type == :tool_calls
      assert length(result.tool_calls) == 1
      assert hd(result.tool_calls).arguments == %{}
    end

    test "normalizes various finish_reason strings" do
      test_cases = [
        {"stop", :stop},
        {"end_turn", :stop},
        {"tool_calls", :tool_calls},
        {"tool_use", :tool_calls},
        {"length", :length},
        {"max_tokens", :length},
        {"content_filter", :content_filter}
      ]

      for {input, expected} <- test_cases do
        chunks = [
          StreamChunk.text("Text"),
          StreamChunk.meta(%{finish_reason: input})
        ]

        stream_response = create_stream_response(stream: chunks)
        result = StreamResponse.classify(stream_response)
        assert result.finish_reason == expected, "Expected #{input} to normalize to #{expected}"
      end
    end
  end

  describe "images/1 and streamed image responses" do
    test "images/1 yields partial frames then the final image" do
      stream_response =
        create_stream_response(stream: image_stream_chunks(2), model: image_model())

      parts = StreamResponse.images(stream_response) |> Enum.to_list()

      assert length(parts) == 3
      assert Enum.all?(parts, &(&1.type == :image))
      assert Enum.map(parts, & &1.metadata.partial?) == [true, true, false]
      assert Enum.map(parts, &Map.get(&1.metadata, :partial_image_index)) == [0, 1, nil]
    end

    test "images/1 ignores text and meta chunks" do
      chunks = [StreamChunk.text("hi"), StreamChunk.meta(%{usage: %{}})] ++ image_stream_chunks(0)
      stream_response = create_stream_response(stream: chunks, model: image_model())

      assert [%ReqLLM.Message.ContentPart{type: :image, data: "final"}] =
               StreamResponse.images(stream_response) |> Enum.to_list()
    end

    test "to_response/1 keeps only the final image and carries image usage" do
      usage = %{
        input_tokens: 20,
        output_tokens: 100,
        total_tokens: 120,
        image_usage: %{generated: %{count: 1, size_class: "1024x1024:low"}}
      }

      stream_response =
        create_stream_response(
          stream: image_stream_chunks(2),
          metadata_handle: create_metadata_handle(%{usage: usage, finish_reason: :stop}),
          model: image_model()
        )

      {:ok, response} = StreamResponse.to_response(stream_response)

      assert [%ReqLLM.Message.ContentPart{type: :image, data: "final"} = final] =
               Response.images(response)

      assert final.metadata.partial? == false
      assert response.usage.image_usage == %{generated: %{count: 1, size_class: "1024x1024:low"}}
      assert response.usage.input_tokens == 20
      assert response.finish_reason == :stop
    end

    test "to_response/1 surfaces a stream that ended in an error" do
      chunks =
        image_stream_chunks(1, final?: false) ++
          [
            StreamChunk.meta(%{
              terminal?: true,
              finish_reason: :error,
              error: "moderation blocked"
            })
          ]

      stream_response =
        create_stream_response(
          stream: chunks,
          metadata_handle:
            create_metadata_handle(%{finish_reason: :error, error: "moderation blocked"}),
          model: image_model()
        )

      assert {:error, "moderation blocked"} = StreamResponse.to_response(stream_response)
    end
  end

  defp image_model, do: %LLMDB.Model{provider: :openai, id: "gpt-image-1.5"}

  defp image_stream_chunks(partial_count, opts \\ []) do
    partials =
      for index <- 0..(partial_count - 1)//1 do
        part = %ReqLLM.Message.ContentPart{
          type: :image,
          data: "preview-#{index}",
          media_type: "image/png",
          metadata: %{partial?: true, partial_image_index: index}
        }

        StreamChunk.content_part(part, %{stream_only?: true})
      end

    final = %ReqLLM.Message.ContentPart{
      type: :image,
      data: "final",
      media_type: "image/png",
      metadata: %{partial?: false}
    }

    terminal =
      StreamChunk.meta(%{
        terminal?: true,
        finish_reason: :stop,
        usage: %{image_usage: %{generated: %{count: 1, size_class: "1024x1024:low"}}}
      })

    if Keyword.get(opts, :final?, true) do
      partials ++ [StreamChunk.content_part(final), terminal]
    else
      partials
    end
  end
end

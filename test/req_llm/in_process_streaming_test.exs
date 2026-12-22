defmodule ReqLLM.InProcessStreamingTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.{Context, StreamChunk, Streaming, StreamResponse}
  alias ReqLLM.Provider.InProcessStream
  alias ReqLLM.StreamResponse.MetadataHandle

  defmodule CanonicalProvider do
    use ReqLLM.Provider,
      id: :canonical_stream_test,
      default_base_url: "in-process://canonical-stream-test"

    @impl ReqLLM.Provider
    def stream_transport(_model, _opts), do: :in_process

    @impl ReqLLM.Provider
    def attach_in_process_stream(_model, _context, opts) do
      case Keyword.get(opts, :test_mode, :success) do
        {:fixture, doc} ->
          {:ok,
           ReqLLM.Test.WireSession.replay_chunks(doc, "canonical_stream_test:canonical-model")}

        :success ->
          {:ok,
           [
             StreamChunk.text("Hello "),
             StreamChunk.text("in process"),
             StreamChunk.meta(%{
               usage: %{input_tokens: 2, output_tokens: 3, total_tokens: 5},
               finish_reason: :stop,
               terminal?: true
             })
           ]}

        :error ->
          {:ok, [StreamChunk.text("partial"), {:error, :upstream_failed}]}

        :blocked ->
          test_pid = Keyword.fetch!(opts, :test_pid)

          stream =
            Stream.repeatedly(fn ->
              send(test_pid, :producer_waiting)

              receive do
                {:chunk, chunk} -> chunk
              end
            end)

          {:ok,
           InProcessStream.new(stream,
             cancel: fn -> send(test_pid, :provider_cancelled) end
           )}

        :backpressure ->
          test_pid = Keyword.fetch!(opts, :test_pid)

          stream =
            [
              StreamChunk.text("one"),
              StreamChunk.text("two"),
              StreamChunk.text("three"),
              StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
            ]
            |> Stream.with_index(1)
            |> Stream.map(fn {chunk, index} ->
              send(test_pid, {:produced, index})
              chunk
            end)

          {:ok, stream}

        :success_with_cancel ->
          test_pid = Keyword.fetch!(opts, :test_pid)

          {:ok,
           InProcessStream.new(
             [StreamChunk.text("done"), StreamChunk.meta(%{terminal?: true})],
             cancel: fn -> send(test_pid, :provider_cancelled) end
           )}

        :slow_cancel ->
          test_pid = Keyword.fetch!(opts, :test_pid)

          stream =
            Stream.repeatedly(fn ->
              send(test_pid, :producer_waiting)

              receive do
                {:chunk, chunk} -> chunk
              end
            end)

          {:ok,
           InProcessStream.new(stream,
             cancel: fn ->
               send(test_pid, {:provider_cancel_started, self()})

               receive do
                 :finish_cancel -> send(test_pid, :provider_cancel_finished)
               end
             end
           )}

        :invalid_stream ->
          test_pid = Keyword.fetch!(opts, :test_pid)

          {:ok,
           InProcessStream.new(:not_enumerable,
             cancel: fn -> send(test_pid, :provider_cancelled) end
           )}

        :invalid_item ->
          {:ok, [:not_a_chunk]}

        :raise_on_attach ->
          raise ArgumentError, "attach failed"

        :plain_not_enumerable ->
          {:ok, :not_enumerable}

        :invalid_cancel ->
          {:ok, InProcessStream.new([StreamChunk.text("never")], cancel: :not_a_function)}

        :throwing_cancel ->
          test_pid = Keyword.fetch!(opts, :test_pid)

          stream =
            Stream.repeatedly(fn ->
              send(test_pid, :producer_waiting)

              receive do
                {:chunk, chunk} -> chunk
              end
            end)

          {:ok,
           InProcessStream.new(stream,
             cancel: fn ->
               send(test_pid, {:provider_cancel_started, self()})
               throw(:cleanup_failed)
             end
           )}

        :raise ->
          {:ok, Stream.map([:item], fn _item -> raise "producer failed" end)}

        :throw ->
          {:ok, Stream.map([:item], fn _item -> throw(:producer_failed) end)}
      end
    end
  end

  defmodule FailingProvider do
    def stream_transport(_model, _opts), do: :in_process
    def attach_in_process_stream(_model, _context, _opts), do: {:error, :boom}
  end

  setup do
    ReqLLM.Test.ProviderRegistration.register_provider(CanonicalProvider)
  end

  test "a registered provider streams canonical chunks through the public API" do
    model = %{provider: :canonical_stream_test, id: "canonical-model"}

    assert {:ok, response} = ReqLLM.stream_text(model, "Hello")
    assert %StreamResponse{} = response
    assert StreamResponse.text(response) == "Hello in process"
    assert StreamResponse.finish_reason(response) == :stop

    usage = StreamResponse.usage(response)
    assert usage.input_tokens == 2
    assert usage.output_tokens == 3
    assert usage.total_tokens == 5
  end

  test "replays canonical fixture chunks through the in-process transport" do
    chunks = [
      StreamChunk.text("recorded"),
      StreamChunk.meta(%{terminal?: true, finish_reason: :stop})
    ]

    fixture = ReqLLM.Test.WireSession.chunks("canonical_stream_test:canonical-model", chunks)
    assert {:ok, response} = start_stream(test_mode: {:fixture, fixture})
    assert StreamResponse.text(response) == "recorded"
    assert StreamResponse.finish_reason(response) == :stop
  end

  test "provider errors use the canonical StreamResponse error path" do
    {:ok, response} = start_stream(test_mode: :error)

    error =
      assert_raise ReqLLM.Error.API.Stream, fn ->
        Enum.to_list(response.stream)
      end

    assert error.cause == :upstream_failed
    assert StreamResponse.finish_reason(response) == :error
  end

  test "explicit cancellation invokes provider cleanup" do
    {:ok, response} = start_stream(test_mode: :blocked, test_pid: self())
    assert_receive :producer_waiting

    assert :ok = StreamResponse.close(response)
    assert_receive :provider_cancelled
  end

  test "successful completion does not invoke provider cancellation" do
    {:ok, response} = start_stream(test_mode: :success_with_cancel, test_pid: self())

    assert StreamResponse.text(response) == "done"
    refute_receive :provider_cancelled, 50
  end

  test "provider cancellation cannot block stream shutdown" do
    {:ok, response} = start_stream(test_mode: :slow_cancel, test_pid: self())
    assert_receive :producer_waiting

    assert :ok = StreamResponse.close(response)
    assert_receive {:provider_cancel_started, cancel_pid}
    refute_receive :provider_cancel_finished, 20

    send(cancel_pid, :finish_cancel)
    assert_receive :provider_cancel_finished
  end

  test "invalid provider streams invoke provider cleanup" do
    assert {:error,
            {:in_process_streaming_failed,
             {:provider_build_failed, {:invalid_in_process_stream, :not_enumerable}}}} =
             start_stream(test_mode: :invalid_stream, test_pid: self())

    assert_receive :provider_cancelled
  end

  test "a provider that raises while building its stream fails startup" do
    log =
      capture_log(fn ->
        assert {:error,
                {:in_process_streaming_failed,
                 {:build_stream_failed, %ArgumentError{message: "attach failed"}}}} =
                 start_stream(test_mode: :raise_on_attach)
      end)

    assert log =~ "Failed to call provider attach_in_process_stream"
  end

  test "a bare value that is not enumerable fails startup" do
    assert {:error,
            {:in_process_streaming_failed,
             {:provider_build_failed, {:invalid_in_process_stream, :not_enumerable}}}} =
             start_stream(test_mode: :plain_not_enumerable)
  end

  test "a cancel callback that is not a zero-arity function fails startup" do
    assert {:error,
            {:in_process_streaming_failed,
             {:provider_build_failed, {:invalid_cancel_callback, :not_a_function}}}} =
             start_stream(test_mode: :invalid_cancel)
  end

  test "a throwing provider cancel callback is logged and does not block close" do
    {:ok, response} = start_stream(test_mode: :throwing_cancel, test_pid: self())
    assert_receive :producer_waiting

    log =
      capture_log(fn ->
        assert :ok = StreamResponse.close(response)
        assert_receive {:provider_cancel_started, cancel_pid}, 1_000
        cancel_ref = Process.monitor(cancel_pid)
        assert_receive {:DOWN, ^cancel_ref, :process, ^cancel_pid, _reason}, 1_000
      end)

    assert log =~ "In-process stream cancellation failed: {:throw, :cleanup_failed}"
  end

  test "metadata collection that outlasts metadata_timeout reports the timeout" do
    {:ok, response} =
      start_stream(test_mode: :blocked, test_pid: self(), metadata_timeout: 20)

    assert_receive :producer_waiting

    log =
      capture_log(fn ->
        assert MetadataHandle.await(response.metadata_handle, 1_000) == %{error: :timeout}
      end)

    assert log =~ "Metadata collection failed: :timeout"
    assert :ok = StreamResponse.close(response)
  end

  test "task startup failures invoke provider cleanup" do
    {:ok, context} = Context.normalize("Hello")

    assert {:error, {:task_start_failed, _reason}} =
             ReqLLM.Streaming.InProcessClient.start_stream(
               CanonicalProvider,
               model(),
               context,
               [test_mode: :success_with_cancel, test_pid: self()],
               self(),
               :missing_task_supervisor
             )

    assert_receive :provider_cancelled
  end

  test "invalid producer items fail through the canonical error path" do
    {:ok, response} = start_stream(test_mode: :invalid_item)

    error =
      assert_raise ReqLLM.Error.API.Stream, fn ->
        Enum.to_list(response.stream)
      end

    assert error.cause == {:invalid_in_process_stream_item, :not_a_chunk}
  end

  test "producer exceptions fail through the canonical error path" do
    {:ok, response} = start_stream(test_mode: :raise)

    error =
      assert_raise ReqLLM.Error.API.Stream, fn ->
        Enum.to_list(response.stream)
      end

    assert %RuntimeError{message: "producer failed"} = error.cause
  end

  test "producer throws fail through the canonical error path" do
    {:ok, response} = start_stream(test_mode: :throw)

    error =
      assert_raise ReqLLM.Error.API.Stream, fn ->
        Enum.to_list(response.stream)
      end

    assert error.cause == {:throw, :producer_failed}
  end

  test "total timeout stops the producer and invokes provider cleanup" do
    {:ok, response} =
      start_stream(
        test_mode: :blocked,
        test_pid: self(),
        total_timeout: 25,
        metadata_timeout: 100
      )

    assert_receive :producer_waiting

    error =
      assert_raise ReqLLM.Error.API.Stream, fn ->
        Enum.to_list(response.stream)
      end

    assert %ReqLLM.Error.API.Timeout{kind: :total} = error.cause
    assert_receive :provider_cancelled
  end

  test "receive timeout cancels an inactive provider stream" do
    {:ok, response} =
      start_stream(
        test_mode: :blocked,
        test_pid: self(),
        receive_timeout: 25
      )

    assert_receive :producer_waiting

    error =
      assert_raise ReqLLM.Error.API.Stream, fn ->
        Enum.to_list(response.stream)
      end

    assert error.cause == :timeout
    assert_receive :provider_cancelled
  end

  test "canonical chunks use StreamServer backpressure" do
    {:ok, response} =
      start_stream(test_mode: :backpressure, test_pid: self(), high_watermark: 1)

    assert_receive {:produced, 1}
    refute_receive {:produced, 2}, 20

    test_pid = self()

    consumer =
      Task.async(fn ->
        response.stream
        |> Stream.each(fn chunk ->
          send(test_pid, {:consumed, chunk})

          receive do
            :continue -> :ok
          end
        end)
        |> Enum.to_list()
      end)

    assert_receive {:consumed, %StreamChunk{text: "one"}}
    assert_receive {:produced, 2}
    refute_receive {:produced, 3}, 20

    send(consumer.pid, :continue)
    assert_receive {:consumed, %StreamChunk{text: "two"}}
    assert_receive {:produced, 3}

    send(consumer.pid, :continue)
    assert_receive {:consumed, %StreamChunk{text: "three"}}
    assert_receive {:produced, 4}

    send(consumer.pid, :continue)
    assert_receive {:consumed, %StreamChunk{type: :meta}}
    send(consumer.pid, :continue)

    assert [_one, _two, _three, %StreamChunk{type: :meta}] = Task.await(consumer)
  end

  test "telemetry identifies the in-process transport" do
    handler_id = "in-process-stream-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:req_llm, :request, :start],
        fn event, measurements, metadata, _config ->
          send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, response} = start_stream()
    assert_receive {[:req_llm, :request, :start], _measurements, %{transport: :in_process}}
    assert StreamResponse.text(response) == "Hello in process"
  end

  test "startup failures identify the in-process transport" do
    {:ok, context} = Context.normalize("Hello")

    assert {:error, {:in_process_streaming_failed, {:provider_build_failed, :boom}}} =
             Streaming.start_stream(FailingProvider, model(), context, [])
  end

  describe "a consumer or owner that stops while the provider is still producing" do
    test "an early halt stops the producer and server, cancels the provider and closes the handle" do
      ctx = start_blocked_stream()
      send(ctx.producer, {:chunk, StreamChunk.text("one")})

      assert [%StreamChunk{text: "one"}] = Enum.take(ctx.response.stream, 1)

      assert_producer_and_server_released(ctx)
      assert_receive :provider_cancelled
      assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
    end

    test "a consumer killed inside its first chunk callback releases the transport but not the handle" do
      ctx = start_blocked_stream()
      parent = self()
      send(ctx.producer, {:chunk, StreamChunk.text("one")})

      consumer =
        spawn(fn ->
          Enum.each(ctx.response.stream, fn _chunk ->
            send(parent, {:in_first_chunk, self()})
            Process.sleep(:infinity)
          end)
        end)

      on_exit(fn -> Process.exit(consumer, :kill) end)
      ref = Process.monitor(consumer)

      assert_receive {:in_first_chunk, ^consumer}
      assert Process.alive?(ctx.server)
      assert Process.alive?(ctx.producer)
      refute_received :provider_cancelled

      Process.exit(consumer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^consumer, :killed}

      assert_producer_and_server_released(ctx)
      assert_receive :provider_cancelled
      assert_handle_stays_until_closed(ctx)
    end

    test "an owner killed without reading takes the server, producer and handle with it" do
      {ctx, owner, ref} = start_owned_blocked_stream()

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}

      assert_producer_and_server_released(ctx)
      assert_receive :provider_cancelled
      assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
    end

    test "an owner that returns normally without reading releases the transport but not the handle" do
      {ctx, owner, ref} = start_owned_blocked_stream()

      send(owner, :exit_now)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

      assert_producer_and_server_released(ctx)
      assert_receive :provider_cancelled
      assert_handle_stays_until_closed(ctx)
    end

    test "an abandoned stream with a live owner is not released until it is closed" do
      ctx = start_blocked_stream()

      Process.sleep(300)

      assert Process.alive?(ctx.server)
      assert Process.alive?(ctx.producer)
      assert Process.alive?(ctx.handle)
      refute_received :provider_cancelled

      assert :ok = StreamResponse.close(ctx.response)
      assert_producer_and_server_released(ctx)
      assert_receive :provider_cancelled
      assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
    end
  end

  defp start_blocked_stream(open \\ &start_stream/1) do
    servers = live(ReqLLM.StreamServer)
    handles = live(MetadataHandle)
    {:ok, response} = open.(test_mode: :blocked, test_pid: self())
    on_exit(fn -> StreamResponse.close(response) end)

    assert_receive :producer_waiting
    assert [server] = MapSet.to_list(MapSet.difference(live(ReqLLM.StreamServer), servers))
    assert [handle] = MapSet.to_list(MapSet.difference(live(MetadataHandle), handles))
    assert handle == response.metadata_handle

    %{
      response: response,
      server: server,
      producer: :sys.get_state(server).http_task,
      handle: handle
    }
  end

  defp start_owned_blocked_stream do
    parent = self()

    open = fn opts ->
      owner =
        spawn(fn ->
          send(parent, {:owner_started, self(), start_stream(opts)})

          receive do
            :exit_now -> :ok
          end
        end)

      on_exit(fn -> Process.exit(owner, :kill) end)
      send(parent, {:owner, owner, Process.monitor(owner)})
      assert_receive {:owner_started, ^owner, result}
      result
    end

    ctx = start_blocked_stream(open)
    assert_receive {:owner, owner, ref}
    {ctx, owner, ref}
  end

  defp live(module) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        Keyword.get(dictionary, :"$initial_call") == {module, :init, 1},
        into: MapSet.new(),
        do: pid
  end

  defp wait_until(fun, attempts \\ 300)
  defp wait_until(_fun, 0), do: false

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end

  defp assert_producer_and_server_released(ctx) do
    assert wait_until(fn -> not Process.alive?(ctx.server) end), "StreamServer still alive"

    assert wait_until(fn -> not Process.alive?(ctx.producer) end),
           "in-process producer still alive"

    assert wait_until(fn ->
             ctx.producer not in Task.Supervisor.children(ReqLLM.TaskSupervisor)
           end)
  end

  defp assert_handle_stays_until_closed(ctx) do
    assert Process.alive?(ctx.handle)
    StreamResponse.close(ctx.response)
    assert wait_until(fn -> not Process.alive?(ctx.handle) end), "metadata handle still alive"
  end

  defp start_stream(opts \\ []) do
    {:ok, context} = Context.normalize("Hello")
    Streaming.start_stream(CanonicalProvider, model(), context, opts)
  end

  defp model do
    %LLMDB.Model{provider: :canonical_stream_test, id: "canonical-model"}
  end
end

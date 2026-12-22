defmodule ReqLLM.OpenTelemetry.StorageTest do
  use ExUnit.Case, async: false

  alias ReqLLM.OpenTelemetry
  alias ReqLLM.OpenTelemetry.Storage

  defmodule Adapter do
    def available?, do: true

    def start_span(_, _, config) do
      span = make_ref()
      send(config[:test_pid], {:span_started, span})
      span
    end

    def set_attributes(_, _, _), do: :ok
    def add_event(_, _, _, _), do: :ok
    def set_status(_, _, _, _), do: :ok

    def end_span(span, config) do
      send(config[:test_pid], {:span_ended, span})
      :ok
    end
  end

  test "attach caller death preserves spans and the instrument cache" do
    owner = self()
    id = "storage-owner-test"
    on_exit(fn -> OpenTelemetry.detach(id) end)

    caller =
      spawn(fn ->
        :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: owner)
        :ets.insert(:req_llm_open_telemetry_instruments, {:storage_probe, :instrument})
        send(owner, :attached)

        receive do
          :exit -> :ok
        end
      end)

    assert_receive :attached
    ref = Process.monitor(caller)
    metadata = %{request_id: "storage-probe", provider: :openai, model: "gpt-5", operation: :chat}

    :telemetry.execute(
      [:req_llm, :request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    assert_receive {:span_started, span}
    send(caller, :exit)
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}
    storage = Process.whereis(Storage)
    assert :ets.info(:req_llm_open_telemetry_spans, :owner) == storage
    assert :ets.info(:req_llm_open_telemetry_instruments, :owner) == storage

    assert :ets.lookup(:req_llm_open_telemetry_instruments, :storage_probe) == [
             {:storage_probe, :instrument}
           ]

    :telemetry.execute([:req_llm, :request, :stop], %{duration: 1}, metadata)
    assert_receive {:span_ended, ^span}
    :ets.delete(:req_llm_open_telemetry_instruments, :storage_probe)
  end

  test "owner restart resets storage and accepts new spans without handler errors" do
    id = "storage-restart-test"
    :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: self())
    on_exit(fn -> OpenTelemetry.detach(id) end)

    metadata = %{
      request_id: "before-restart",
      provider: :openai,
      model: "gpt-5",
      operation: :chat
    }

    :telemetry.execute(
      [:req_llm, :request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    assert_receive {:span_started, old_span}
    :ok = Supervisor.terminate_child(ReqLLM.Supervisor, Storage)
    assert {:ok, _pid} = Supervisor.restart_child(ReqLLM.Supervisor, Storage)
    assert :ets.lookup(:req_llm_open_telemetry_spans, {id, "before-restart"}) == []
    :telemetry.execute([:req_llm, :request, :stop], %{duration: 1}, metadata)
    refute_receive {:span_ended, ^old_span}, 10
    metadata = %{metadata | request_id: "after-restart"}

    :telemetry.execute(
      [:req_llm, :request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    assert_receive {:span_started, new_span}
    :telemetry.execute([:req_llm, :request, :stop], %{duration: 1}, metadata)
    assert_receive {:span_ended, ^new_span}
    assert OpenTelemetry.prune_stale_spans(id, 0) == 0
  end

  test "concurrent terminal events end each span once" do
    id = "storage-terminal-race"
    :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: self())
    on_exit(fn -> OpenTelemetry.detach(id) end)

    metadata =
      for n <- 1..20 do
        meta = %{request_id: "terminal-#{n}", provider: :openai, model: "probe", operation: :chat}
        :telemetry.execute([:req_llm, :request, :start], %{}, meta)
        assert_receive {:span_started, span}
        {meta, span}
      end

    for _ <- 1..32, {meta, _span} <- metadata do
      meta
    end
    |> Task.async_stream(
      fn meta -> :telemetry.execute([:req_llm, :request, :stop], %{duration: 1}, meta) end,
      max_concurrency: 32
    )
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)

    for {_meta, span} <- metadata, do: assert_receive({:span_ended, ^span})
    refute_received {:span_ended, _span}
  end

  test "prune and detach treat handler IDs as values instead of ETS patterns" do
    for id <- [:_, "$1", {:nested, :_}, "other-handler"] do
      :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: self())
      on_exit(fn -> OpenTelemetry.detach(id) end)
    end

    :telemetry.execute([:req_llm, :request, :start], %{}, %{request_id: "same-request"})

    assert OpenTelemetry.prune_stale_spans(:_, 0) == 1
    assert :ok = OpenTelemetry.detach({:nested, :_})
    assert OpenTelemetry.prune_stale_spans("$1", 0) == 1
    assert OpenTelemetry.prune_stale_spans("other-handler", 0) == 1
  end

  test "pattern-shaped IDs attach and detach independently of other listeners" do
    listener = {:nested, make_ref()}
    :ok = OpenTelemetry.attach(listener, adapter: Adapter, test_pid: self())
    on_exit(fn -> OpenTelemetry.detach(listener) end)

    event = [:req_llm, :request, :start]
    assert Enum.any?(:telemetry.list_handlers(event), &(&1.id == listener))

    for id <- [:_, :"$1", {:nested, :_}, [:nested, :"$2"], [:nested | :_], %{key: :_}] do
      assert :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: self())
      on_exit(fn -> OpenTelemetry.detach(id) end)
      assert {:error, :already_exists} = OpenTelemetry.attach(id, adapter: Adapter)

      :telemetry.execute(event, %{}, %{request_id: "pattern-id"})
      assert OpenTelemetry.prune_stale_spans(id, 0) == 1
      assert OpenTelemetry.prune_stale_spans(listener, 0) == 1
      assert :ok = OpenTelemetry.detach(id)

      :telemetry.execute(event, %{}, %{request_id: "after-detach"})
      assert OpenTelemetry.prune_stale_spans(id, 0) == 0
      assert OpenTelemetry.prune_stale_spans(listener, 0) == 1
    end
  end

  test "overlapping map IDs and a registration key used as an ID remain distinct" do
    event = [:req_llm, :request, :start]
    id = %{name: :probe, index: 1}
    assert :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: self())
    on_exit(fn -> OpenTelemetry.detach(id) end)

    handler =
      Enum.find(:telemetry.list_handlers(event), fn handler ->
        is_list(handler.config) and handler.config[:handler_id] == id
      end)

    assert handler.id != id

    for other <- [%{name: :probe}, handler.id] do
      assert :ok = OpenTelemetry.attach(other, adapter: Adapter, test_pid: self())
      on_exit(fn -> OpenTelemetry.detach(other) end)
      :telemetry.execute(event, %{}, %{request_id: "map-ids"})
      assert OpenTelemetry.prune_stale_spans(other, 0) == 1
      assert :ok = OpenTelemetry.detach(other)
      assert OpenTelemetry.prune_stale_spans(id, 0) == 1
    end

    :telemetry.execute(event, %{}, %{request_id: "retained"})
    assert OpenTelemetry.prune_stale_spans(id, 0) == 1
  end

  test "detaching an absent wildcard cannot remove an unrelated telemetry handler" do
    event = [:req_llm, :test, :listener]
    listener = make_ref()
    :ok = :telemetry.attach(listener, event, &__MODULE__.notify/4, self())
    on_exit(fn -> :telemetry.detach(listener) end)

    assert :ok = OpenTelemetry.detach(:_)
    :telemetry.execute(event, %{}, %{})
    assert_received :notified
  end

  def notify(_event, _measurements, _metadata, pid), do: send(pid, :notified)

  test "ready ETS tables do not require a call to the storage owner" do
    id = "storage-table-hot-path"
    :ok = OpenTelemetry.attach(id, adapter: Adapter, test_pid: self())
    on_exit(fn -> OpenTelemetry.detach(id) end)
    storage = Process.whereis(Storage)
    :ok = :sys.suspend(storage)
    on_exit(fn -> :sys.resume(storage) end)

    task =
      Task.async(fn ->
        meta = %{request_id: "hot-path", provider: :openai, model: "probe", operation: :chat}
        :telemetry.execute([:req_llm, :request, :start], %{}, meta)
        :telemetry.execute([:req_llm, :request, :stop], %{duration: 1}, meta)
      end)

    result = Task.yield(task, 500) || Task.shutdown(task, :brutal_kill)
    assert result == {:ok, :ok}
    assert_receive {:span_started, span}
    assert_receive {:span_ended, ^span}
  end
end

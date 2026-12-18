defmodule ReqLLM.StreamResponse.MetadataHandleTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.StreamResponse.MetadataHandle

  describe "MetadataHandle lifecycle" do
    test "stop/1 terminates an in-progress collector" do
      {:ok, metadata_handle} =
        MetadataHandle.start_link(fn ->
          receive do
            :finish -> %{}
          end
        end)

      assert :ok = MetadataHandle.stop(metadata_handle)
      refute Process.alive?(metadata_handle)
      assert :ok = MetadataHandle.stop(metadata_handle)
    end

    test "stop/1 is safe for concurrent callers" do
      {:ok, metadata_handle} =
        MetadataHandle.start_link(fn ->
          receive do
            :finish -> %{}
          end
        end)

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

      assert Enum.map(callers, &Task.await(&1)) == List.duplicate(:ok, 100)
      refute Process.alive?(metadata_handle)
    end

    test "multiple readers share one fetch and the result remains available until stop" do
      parent = self()

      {:ok, handle} =
        MetadataHandle.start_link(fn ->
          send(parent, {:collecting, self()})

          receive do
            :finish -> %{finish_reason: :stop}
          end
        end)

      assert_receive {:collecting, worker}
      readers = for _ <- 1..4, do: Task.async(fn -> MetadataHandle.await(handle) end)
      send(worker, :finish)
      assert Enum.map(readers, &Task.await/1) == List.duplicate(%{finish_reason: :stop}, 4)
      assert MetadataHandle.await(handle) == %{finish_reason: :stop}
      refute_received {:collecting, _}
      assert :ok = MetadataHandle.stop(handle)
    end

    @tag :capture_log
    test "failed collectors return empty metadata without blocking a reader" do
      for fetch <- [fn -> raise "unavailable" end, fn -> exit(:offline) end] do
        {:ok, handle} = MetadataHandle.start_link(fetch)
        assert MetadataHandle.await(handle, 1_000) == %{}
        assert :ok = MetadataHandle.stop(handle)
      end
    end
  end
end

defmodule ReqLLM.TimeoutBudgetTest do
  use ExUnit.Case, async: false

  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.TimeoutBudget

  setup do
    ReqLLM.TestSupport.ApplicationConfig.isolate!([:total_timeout, :stream_idle_timeout])
  end

  test "preserves unlimited and legacy defaults when options are omitted" do
    assert TimeoutBudget.total_timeout([]) == :infinity
    assert TimeoutBudget.stream_idle_timeout([]) == :legacy
    assert TimeoutBudget.deadline([]) == :infinity
  end

  test "reads opt-in application defaults and lets call options win" do
    Application.put_env(:req_llm, :total_timeout, 30_000)
    Application.put_env(:req_llm, :stream_idle_timeout, 5_000)

    assert TimeoutBudget.total_timeout([]) == 30_000
    assert TimeoutBudget.total_timeout(total_timeout: 60_000) == 60_000
    assert TimeoutBudget.stream_idle_timeout([]) == {:configured, 5_000}

    assert TimeoutBudget.stream_idle_timeout(stream_idle_timeout: :infinity) ==
             {:configured, :infinity}
  end

  test "rejects invalid application defaults" do
    Application.put_env(:req_llm, :total_timeout, 0)

    assert_raise ReqLLM.Error.Invalid.Parameter, ~r/total_timeout/, fn ->
      TimeoutBudget.total_timeout([])
    end

    Application.put_env(:req_llm, :stream_idle_timeout, "slow")

    assert_raise ReqLLM.Error.Invalid.Parameter, ~r/stream_idle_timeout/, fn ->
      TimeoutBudget.stream_idle_timeout([])
    end
  end

  test "an expired deadline stops a buffered request before dispatch" do
    deadline = %{timeout: 80, expires_at: System.monotonic_time(:millisecond) - 1}

    request =
      Request.new(
        url: "https://example.invalid",
        adapter: fn _ -> flunk("expired request reached the adapter") end
      )

    assert {:error, %ReqLLM.Error.API.Timeout{kind: :total, timeout: 80}} =
             Client.request(request, deadline: deadline)
  end

  test "bounds retries within the total deadline" do
    assert {{:error, %ReqLLM.Error.API.Timeout{kind: :total, timeout: 80}}, 2} =
             run_attempts(80, [max_retries: 3], fn _ ->
               Process.sleep(50)
               {:error, %Mint.TransportError{reason: :closed}}
             end)
  end

  test "stops retrying once the deadline passes, even when the caller wakes late" do
    caller = self()
    suspender = Task.async(fn -> suspend_until_worker_exits(caller) end)

    assert {{:error, %ReqLLM.Error.API.Timeout{kind: :total, timeout: 100}}, 1} =
             run_attempts(100, [max_retries: 3], fn attempt ->
               if attempt == 1, do: send(suspender.pid, {:attempt_started, self()})
               Process.sleep(150)
               {:error, %Mint.TransportError{reason: :timeout}}
             end)

    assert :ok = Task.await(suspender)
  end

  test "does not retry when the requested delay exceeds the remaining budget" do
    opts = [
      retry: fn _, _ -> {:delay, 5_000} end,
      on_retry: fn _ -> flunk("scheduled a retry beyond the deadline") end
    ]

    assert {{:error, %Mint.TransportError{reason: :closed}}, 1} =
             run_attempts(1_000, opts, fn _ -> {:error, %Mint.TransportError{reason: :closed}} end)
  end

  test "allows a retry that succeeds before the deadline" do
    assert {{:ok, %HTTPResponse{status: 200}}, 2} =
             run_attempts(1_000, [max_retries: 1], fn
               1 -> {:error, %Mint.TransportError{reason: :closed}}
               2 -> {:ok, HTTPResponse.new(status: 200)}
             end)
  end

  test "preserves request exceptions under a finite budget" do
    request =
      Request.new(
        url: "https://example.invalid",
        adapter: fn _request -> raise "adapter failed" end
      )

    assert_raise RuntimeError, "adapter failed", fn ->
      run_request(request, TimeoutBudget.deadline(total_timeout: 1_000))
    end
  end

  for budget <- [1_000, :infinity] do
    @budget budget

    test "preserves the caller's OpenTelemetry context with a #{@budget} budget" do
      parent = :otel_tracer.from_remote_span(123, 456, 1)

      caller_ctx =
        :otel_ctx.new()
        |> :otel_tracer.set_current_span(parent)
        |> :otel_baggage.set("timeout-test", "caller")

      token = :otel_ctx.attach(caller_ctx)
      test_pid = self()

      request =
        Request.new(
          url: "https://example.invalid",
          adapter: fn _request ->
            send(test_pid, {:request_ctx, self(), :otel_ctx.get_current()})
            {:ok, HTTPResponse.new(status: 200)}
          end
        )

      try do
        assert {:ok, %HTTPResponse{status: 200}} =
                 run_request(request, TimeoutBudget.deadline(total_timeout: @budget))

        assert_received {:request_ctx, request_pid, ^caller_ctx}
        assert :otel_tracer.current_span_ctx() == parent
        assert :otel_baggage.get_all() == %{"timeout-test" => {"caller", []}}

        if @budget == :infinity do
          assert request_pid == self()
        else
          assert request_pid != self()
        end
      after
        :otel_ctx.detach(token)
      end
    end
  end

  test "isolates task context changes from the caller and subsequent requests" do
    caller_ctx = :otel_ctx.new() |> :otel_ctx.set_value(:caller, make_ref())
    token = :otel_ctx.attach(caller_ctx)

    request =
      Request.new(
        url: "https://example.invalid",
        adapter: fn _request ->
          assert :otel_ctx.get_current() == caller_ctx
          :otel_ctx.set_value(:task_only, true)
          {:ok, HTTPResponse.new(status: 200)}
        end
      )

    try do
      for _ <- 1..2 do
        assert {:ok, %HTTPResponse{status: 200}} =
                 run_request(request, TimeoutBudget.deadline(total_timeout: 1_000))

        assert :otel_ctx.get_current() == caller_ctx
      end
    after
      :otel_ctx.detach(token)
    end
  end

  test "accepts a finite budget without an active OpenTelemetry context" do
    token = :otel_ctx.attach(:otel_ctx.new())

    request =
      Request.new(
        url: "https://example.invalid",
        adapter: fn _request ->
          assert :otel_ctx.get_current() == %{}
          {:ok, HTTPResponse.new(status: 200)}
        end
      )

    try do
      assert {:ok, %HTTPResponse{status: 200}} =
               run_request(request, TimeoutBudget.deadline(total_timeout: 1_000))
    after
      :otel_ctx.detach(token)
    end
  end

  defp run_attempts(timeout, opts, response) do
    count = :atomics.new(1, [])
    adapter = fn _ -> response.(:atomics.add_get(count, 1, 1)) end
    request = Request.new([url: "https://example.invalid", adapter: adapter] ++ opts)
    result = run_request(request, TimeoutBudget.deadline(total_timeout: timeout))
    {result, :atomics.get(count, 1)}
  end

  defp suspend_until_worker_exits(caller) do
    assert_receive {:attempt_started, worker}, 1_000
    ref = Process.monitor(worker)
    :erlang.suspend_process(caller)

    try do
      assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 1_000
      :ok
    after
      :erlang.resume_process(caller)
    end
  end

  defp run_request(request, deadline) do
    TimeoutBudget.run(deadline, &Client.request(request, deadline: &1))
  end
end

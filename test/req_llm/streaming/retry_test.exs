defmodule ReqLLM.Streaming.RetryTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.RetryPolicy
  alias ReqLLM.TimeoutBudget

  test "buffered retry statuses do not change the streaming retry policy" do
    for {status, statuses, expected} <- [{503, [503], :halt}, {429, [], {:retry, 0}}] do
      response = %ReqLLM.HTTP.Response{status: status, headers: [{"retry-after", "0"}]}

      assert RetryPolicy.decide(:stream, 0, response, response, retry_statuses: statuses) ==
               expected
    end
  end

  test "resolves Finch checkout options through HTTP.Pool for stream requests" do
    request =
      Request.new(
        method: :post,
        url: "https://example.com/stream",
        pool_timeout: 30_000,
        pool_strategy: :random,
        receive_timeout: 1_000,
        request_timeout: 60_000
      )

    {_finch_name, opts, _build_opts} = Pool.resolve_finch_options(request.options, [])

    assert opts[:pool_timeout] == 30_000
    assert opts[:pool_strategy] == :random
    assert opts[:receive_timeout] == 1_000
    assert opts[:request_timeout] == 60_000
  end

  test "retries transient transport errors before any data is received" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    test_pid = self()

    adapter = fn _request, acc, callback ->
      attempt = Agent.get_and_update(counter, fn current -> {current + 1, current + 1} end)
      acc = callback.({:status, 200}, acc)
      acc = callback.({:headers, [{"content-type", "text/event-stream"}]}, acc)

      case attempt do
        1 ->
          {:error, %Mint.TransportError{reason: :closed}, acc}

        2 ->
          acc = callback.({:data, "hello"}, acc)
          acc = callback.(:done, acc)
          {:ok, acc}
      end
    end

    callback = fn event, acc -> [event | acc] end

    assert {:ok, events} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               callback,
               max_retries: 1,
               receive_timeout: 1_000,
               on_retry: fn retry -> send(test_pid, {:retry_timing, retry}) end
             )

    assert Agent.get(counter, & &1) == 2

    assert Enum.reverse(events) == [
             {:status, 200},
             {:headers, [{"content-type", "text/event-stream"}]},
             {:data, "hello"},
             :done
           ]

    assert_receive {:retry_timing, retry}
    assert retry.attempt == 1
    assert retry.next_attempt == 2
    assert retry.max_retries == 1
    assert retry.delay == 0
    assert retry.duration >= 0
    assert retry.http_status == 200
  end

  test "does not retry transient transport errors after data has been received" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    test_pid = self()

    adapter = fn _request, acc, callback ->
      Agent.update(counter, &(&1 + 1))
      acc = callback.({:data, "partial"}, acc)
      {:error, %Mint.TransportError{reason: :timeout}, acc}
    end

    callback = fn event, acc ->
      send(test_pid, {:stream_event, event})
      [event | acc]
    end

    assert {:error, %Mint.TransportError{reason: :timeout}} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               callback,
               max_retries: 3,
               receive_timeout: 1_000
             )

    assert Agent.get(counter, & &1) == 1
    assert_received {:stream_event, {:data, "partial"}}
  end

  test "does not retry non-retryable transport errors" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    adapter = fn _request, acc, _callback ->
      Agent.update(counter, &(&1 + 1))
      {:error, %Mint.TransportError{reason: :protocol_not_negotiated}, acc}
    end

    assert {:error, %Mint.TransportError{reason: :protocol_not_negotiated}} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               fn event, acc -> [event | acc] end,
               max_retries: 3,
               receive_timeout: 1_000
             )

    assert Agent.get(counter, & &1) == 1
  end

  test "retries 429 responses before forwarding events to the callback" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    adapter = fn _request, acc, callback ->
      attempt = Agent.get_and_update(counter, fn current -> {current + 1, current + 1} end)

      case attempt do
        1 ->
          acc = callback.({:status, 429}, acc)
          acc = callback.({:headers, [{"retry-after", "0"}]}, acc)
          acc = callback.({:data, ~s({"error":{"message":"Too many requests"}})}, acc)
          acc = callback.(:done, acc)
          {:ok, acc}

        2 ->
          acc = callback.({:status, 200}, acc)
          acc = callback.({:headers, [{"content-type", "text/event-stream"}]}, acc)
          acc = callback.({:data, "hello"}, acc)
          acc = callback.(:done, acc)
          {:ok, acc}
      end
    end

    assert {:ok, events} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               fn event, acc -> [event | acc] end,
               max_retries: 1,
               receive_timeout: 1_000
             )

    assert Agent.get(counter, & &1) == 2

    assert Enum.reverse(events) == [
             {:status, 200},
             {:headers, [{"content-type", "text/event-stream"}]},
             {:data, "hello"},
             :done
           ]
  end

  test "returns a single final 429 error after retries are exhausted" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    test_pid = self()

    adapter = fn _request, acc, callback ->
      Agent.update(counter, &(&1 + 1))
      acc = callback.({:status, 429}, acc)
      acc = callback.({:headers, [{"retry-after", "0"}]}, acc)
      acc = callback.({:data, "Too many requests"}, acc)
      acc = callback.(:done, acc)
      {:ok, acc}
    end

    callback = fn event, acc ->
      send(test_pid, {:stream_event, event})
      [event | acc]
    end

    assert {:error, %ReqLLM.Error.API.Request{} = error} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               callback,
               max_retries: 1,
               receive_timeout: 1_000
             )

    assert Agent.get(counter, & &1) == 2
    assert error.status == 429
    assert error.reason == "Too many requests"
    assert error.response_body == "Too many requests"
    assert error.headers == [{"retry-after", "0"}]
    assert error.retryable == true
    assert_received {:stream_event, {:status, 429}}
    assert_received {:stream_event, {:headers, [{"retry-after", "0"}]}}
  end

  test "buffers a 503 response and returns one structured API failure" do
    test_pid = self()

    adapter = fn _request, acc, callback ->
      acc = callback.({:status, 503}, acc)
      acc = callback.({:headers, [{"content-type", "application/json"}]}, acc)
      acc = callback.({:data, ~s({"error":{"code":"over)}, acc)
      acc = callback.({:data, ~s(loaded","message":"try later"}})}, acc)
      acc = callback.(:done, acc)
      {:ok, acc}
    end

    callback = fn event, acc ->
      send(test_pid, {:stream_event, event})
      [event | acc]
    end

    assert {:error, %ReqLLM.Error.API.Request{} = error} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               callback,
               max_retries: 0,
               receive_timeout: 1_000
             )

    assert error.status == 503
    assert error.reason == "try later"
    assert error.provider_code == "overloaded"
    assert error.retryable == true
    assert_received {:stream_event, {:status, 503}}
    assert_received {:stream_event, {:headers, [{"content-type", "application/json"}]}}
  end

  test "retries 429 errors returned from the streaming transport" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    adapter = fn _request, acc, callback ->
      attempt = Agent.get_and_update(counter, fn current -> {current + 1, current + 1} end)

      case attempt do
        1 ->
          acc = callback.({:status, 429}, acc)
          acc = callback.({:headers, [{"retry-after", "0"}]}, acc)
          {:error, :server_busy, acc}

        2 ->
          acc = callback.({:status, 200}, acc)
          acc = callback.({:headers, [{"content-type", "text/event-stream"}]}, acc)
          acc = callback.({:data, "hello"}, acc)
          acc = callback.(:done, acc)
          {:ok, acc}
      end
    end

    assert {:ok, events} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               fn event, acc -> [event | acc] end,
               max_retries: 1,
               receive_timeout: 1_000
             )

    assert Agent.get(counter, & &1) == 2

    assert Enum.reverse(events) == [
             {:status, 200},
             {:headers, [{"content-type", "text/event-stream"}]},
             {:data, "hello"},
             :done
           ]
  end

  test "respects RetryPolicy pool_not_available delay and TimeoutBudget deadline clamping" do
    assert {:retry, 250} =
             RetryPolicy.decide(:stream, 0, %Finch.Error{reason: :pool_not_available}, nil,
               max_retries: 1
             )

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    adapter = fn _request, acc, callback ->
      Agent.update(counter, &(&1 + 1))
      acc = callback.({:status, 429}, acc)
      acc = callback.({:headers, [{"retry-after", "5"}]}, acc)
      {:ok, acc}
    end

    deadline = TimeoutBudget.deadline(total_timeout: 80)

    assert {:error, %ReqLLM.Error.API.Request{status: 429}} =
             Client.stream(
               [method: :post, url: "https://example.com/stream", adapter: adapter],
               [],
               fn event, acc -> [event | acc] end,
               max_retries: 3,
               deadline: deadline
             )

    assert Agent.get(counter, & &1) == 1
  end
end

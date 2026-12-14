defmodule ReqLLM.Streaming.RetryTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Client
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.RetryPolicy
  alias ReqLLM.TimeoutBudget

  test "buffered retry statuses do not change the streaming retry policy" do
    for {status, statuses, expected} <- [{503, [503], :halt}, {429, [], {:retry, 0}}] do
      response = %ReqLLM.HTTP.Response{status: status, headers: [{"retry-after", "0"}]}

      assert RetryPolicy.decide(:stream, 0, response, response, retry_statuses: statuses) ==
               expected
    end
  end

  test "buffered requests use custom retry statuses in place of the defaults" do
    for {status, statuses, expected} <- [{503, [503], {:retry, 0}}, {429, [], :halt}] do
      response = %ReqLLM.HTTP.Response{status: status, headers: [{"retry-after", "0"}]}

      assert RetryPolicy.decide(:buffered, 0, response, response, retry_statuses: statuses) ==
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

  @success [
    {:status, 200},
    {:headers, [{"content-type", "text/event-stream"}]},
    {:data, "hello"},
    :done
  ]
  @rate_limit [{:status, 429}, {:headers, [{"retry-after", "0"}]}]

  test "retries transient transport errors before any data is received" do
    owner = self()
    first = [{:status, 200}, {:headers, [{"content-type", "text/event-stream"}]}]

    assert {:ok, events} =
             run_stream(
               [{first, {:error, %Mint.TransportError{reason: :closed}}}, {@success, :ok}],
               max_retries: 1,
               on_retry: fn retry -> send(owner, {:retry_timing, retry}) end
             )

    assert_success(events)
    assert_callbacks(first ++ Enum.reverse(events))
    assert_receive {:retry_timing, retry}
    assert retry.attempt == 1
    assert retry.next_attempt == 2
    assert retry.max_retries == 1
    assert retry.delay == 0
    assert retry.duration >= 0
    assert retry.http_status == 200
    refute_received {:retry_timing, _}
  end

  test "does not retry transient transport errors after data has been received" do
    error = %Mint.TransportError{reason: :timeout}

    assert {:error, ^error} =
             run_stream([{[{:data, "partial"}], {:error, error}}], max_retries: 3)

    assert_callbacks([{:data, "partial"}])
  end

  test "does not retry non-retryable transport errors" do
    error = %Mint.TransportError{reason: :protocol_not_negotiated}

    assert {:error, ^error} = run_stream([{[], {:error, error}}], max_retries: 3)
    assert_callbacks([])
  end

  test "retries 429 responses before forwarding events to the callback" do
    first = @rate_limit ++ [{:data, ~s({"error":{"message":"Too many requests"}})}, :done]

    assert {:ok, events} = run_stream([{first, :ok}, {@success, :ok}], max_retries: 1)
    assert_success(events)
    assert_callbacks(Enum.reverse(events))
  end

  test "returns a single final 429 error after retries are exhausted" do
    attempt = {@rate_limit ++ [{:data, "Too many requests"}, :done], :ok}

    assert {:error, %ReqLLM.Error.API.Request{} = error} =
             run_stream([attempt, attempt], max_retries: 1)

    assert error.status == 429
    assert error.reason == "Too many requests"
    assert error.response_body == "Too many requests"
    assert error.headers == [{"retry-after", "0"}]
    assert error.retryable == true
    assert_callbacks([{:status, 429}, {:headers, [{"retry-after", "0"}]}])
  end

  test "buffers a 503 response and returns one structured API failure" do
    events = [
      {:status, 503},
      {:headers, [{"content-type", "application/json"}]},
      {:data, ~s({"error":{"code":"over)},
      {:data, ~s(loaded","message":"try later"}})},
      :done
    ]

    assert {:error, %ReqLLM.Error.API.Request{} = error} =
             run_stream([{events, :ok}], max_retries: 0)

    assert error.status == 503
    assert error.reason == "try later"
    assert error.provider_code == "overloaded"
    assert error.retryable == true
    assert_callbacks([{:status, 503}, {:headers, [{"content-type", "application/json"}]}])
  end

  test "retries 429 errors returned from the streaming transport" do
    assert {:ok, events} =
             run_stream([{@rate_limit, {:error, :server_busy}}, {@success, :ok}], max_retries: 1)

    assert_success(events)
    assert_callbacks(Enum.reverse(events))
  end

  test "respects RetryPolicy pool_not_available delay and TimeoutBudget deadline clamping" do
    assert {:retry, 250} =
             RetryPolicy.decide(:stream, 0, %Finch.Error{reason: :pool_not_available}, nil,
               max_retries: 1
             )

    events = [{:status, 429}, {:headers, [{"retry-after", "5"}]}]
    deadline = TimeoutBudget.deadline(total_timeout: 80)

    assert {:error, %ReqLLM.Error.API.Request{status: 429}} =
             run_stream([{events, :ok}], max_retries: 3, deadline: deadline)

    assert_callbacks([{:status, 429}, {:headers, [{"retry-after", "5"}]}])
  end

  defp run_stream(attempts, opts) do
    counter = :atomics.new(1, [])
    owner = self()

    adapter = fn _request, acc, callback ->
      index = :atomics.add_get(counter, 1, 1) - 1
      {events, result} = Enum.fetch!(attempts, index)
      acc = Enum.reduce(events, acc, callback)

      case result do
        :ok -> {:ok, acc}
        {:error, reason} -> {:error, reason, acc}
      end
    end

    callback = fn event, acc ->
      send(owner, {:stream_event, event})
      [event | acc]
    end

    request = [method: :post, url: "https://example.com/stream", adapter: adapter]
    result = Client.stream(request, [], callback, Keyword.put_new(opts, :receive_timeout, 1_000))
    assert :atomics.get(counter, 1) == length(attempts)
    result
  end

  defp assert_success(events) do
    assert Enum.reverse(events) == [
             {:status, 200},
             {:headers, [{"content-type", "text/event-stream"}]},
             {:data, "hello"},
             :done
           ]
  end

  defp assert_callbacks(expected) do
    for event <- expected do
      assert_received {:stream_event, actual}
      assert actual == event
    end

    refute_received {:stream_event, _}
  end
end

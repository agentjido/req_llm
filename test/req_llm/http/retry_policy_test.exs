defmodule ReqLLM.HTTP.RetryPolicyTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Error.API.Request, as: RequestError
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTP.RetryPolicy

  test "rate limits honor Retry-After in responses and exceptions within budget" do
    headers = [{"retry-after", "2"}]

    for target <- [
          Response.new(status: 429, headers: headers),
          RequestError.exception(status: 429, reason: "busy", headers: headers)
        ],
        source <- [:operation, :buffered, :stream] do
      assert {:retry, 2000} = RetryPolicy.decide(source, 0, 1, target)
      assert :halt = RetryPolicy.decide(source, 1, 1, target)
      assert :halt = RetryPolicy.decide(source, 1, target, headers, max_retries: 1)
    end

    assert 429 in RetryPolicy.default_retry_statuses()
    refute RetryPolicy.within_budget?(0, nil)

    for mode <- [:stream, :buffered],
        do:
          assert(
            RetryPolicy.default_delay(mode, 0, Response.new(status: 429, headers: headers), nil) ==
              2000
          )

    assert {:retry, 1000} = RetryPolicy.decide(:stream, 0, nil, nil, status: 429)
  end

  test "both call forms respect the lower retry limit and preserve defaults" do
    for mode <- [:buffered, :operation, :stream, :codex] do
      assert :halt = RetryPolicy.decide(mode, 1, 1, :closed, max_retries: 2)
      assert :halt = RetryPolicy.decide(mode, 1, 2, :closed, max_retries: 1)
      assert :halt = RetryPolicy.decide(mode, 1, :closed, nil, max_retries: nil)
      assert {:retry, _} = RetryPolicy.decide(mode, 1, 2, :closed, max_retries: 2)
    end

    last = RetryPolicy.default_max_retries()
    assert :halt = RetryPolicy.decide(:stream, last, :closed, nil)
    assert {:retry, 0} = RetryPolicy.decide(:buffered, last, :closed, nil)
  end

  test "wrapped transport errors and pool waits use different delays" do
    wrapped =
      {:shutdown,
       {:http_task_failed, %Finch.TransportError{source: %Mint.TransportError{reason: :closed}}}}

    for source <- [:stream, :buffered, :codex, :operation] do
      assert RetryPolicy.retryable_transport?(source, wrapped)
      refute RetryPolicy.retryable_transport?(source, %{reason: :invalid})
    end

    assert RetryPolicy.default_delay(:stream, 0, nil, :pool_not_available) == 250
    assert RetryPolicy.default_delay(:buffered, 0, nil, :closed) == 0
    assert RetryPolicy.decide(:stream, 0, wrapped, nil) == {:retry, 0}
  end

  test "status and delay rules stay specific to each transport" do
    for status <- [408, 500, 529] do
      response = Response.new(status: status)

      for mode <- [:operation, :buffered] do
        assert {:retry, 950} = RetryPolicy.decide(mode, 0, response, [], random: fn -> 0.5 end)
      end

      assert :halt = RetryPolicy.decide(:stream, 0, response, [])
      expected = if status == 500, do: {:retry, 1000}, else: :halt
      assert RetryPolicy.decide(:codex, 0, response, []) == expected
    end

    assert {:retry, 250} = RetryPolicy.decide(:stream, 0, :pool_not_available, [])

    for mode <- [:operation, :buffered, :codex] do
      assert :halt = RetryPolicy.decide(mode, 0, :pool_not_available, [])
    end
  end

  test "Codex accounts for retries made by a previous layer and caps the delay" do
    error = RequestError.exception(status: 503, reason: "busy")

    for {request, ms} <- [
          {%{options: %{retry_count: 2}}, 4000},
          {%{private: %{retry_count: 5}}, 8000}
        ] do
      assert {:retry, ^ms} = RetryPolicy.decide(:codex, 1, 3, error, request: request)
    end

    assert {:retry, 1000} = RetryPolicy.decide(:codex, 0, 1, :timeout)
    assert :halt = RetryPolicy.decide(:codex, 0, 1, :invalid)
  end
end

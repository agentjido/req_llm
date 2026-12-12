defmodule ReqLLM.Test.StreamServerHelpers do
  @moduledoc """
  Shared test helpers for StreamServer testing.

  Provides:
  - MockProvider: A test provider implementing decode_stream_event for common SSE patterns
  - Helper functions for starting servers and mocking HTTP tasks
  - Utilities for testing StreamServer behavior in isolation
  """

  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamServer

  defmodule MockProvider do
    @moduledoc """
    Mock provider for testing StreamServer SSE parsing and token queuing.

    Implements decode_stream_event to handle common SSE patterns:
    - OpenAI-style: `{"choices": [{"delta": {"content": "..."}}]}`
    - Anthropic-style: `{"type": "content_block_delta", "delta": {"text": "..."}}`
    - Usage metadata: `{"usage": {...}}`
    """
    @behaviour ReqLLM.Provider

    def decode_stream_event(
          %{data: %{"choices" => [%{"delta" => %{"content" => content}}]}},
          _model
        )
        when is_binary(content) do
      [StreamChunk.text(content)]
    end

    def decode_stream_event(
          %{data: %{"type" => "content_block_delta", "delta" => %{"text" => text}}},
          _model
        ) do
      [StreamChunk.text(text)]
    end

    def decode_stream_event(%{data: %{"usage" => usage}}, _model) do
      [StreamChunk.meta(%{usage: usage})]
    end

    def decode_stream_event(
          %{data: %{"choices" => [%{"finish_reason" => reason}]}},
          _model
        )
        when is_binary(reason) do
      [StreamChunk.meta(%{finish_reason: reason})]
    end

    def decode_stream_event(%{data: %{"event" => "terminal"}}, _model) do
      [StreamChunk.meta(%{terminal?: true})]
    end

    def decode_stream_event(%{data: %{"event" => "keepalive"}}, _model) do
      [StreamChunk.meta(%{keepalive?: true})]
    end

    def decode_stream_event(_event, _model), do: []

    def prepare_request(_op, _model, _data, _opts), do: {:error, :not_implemented}
    def decode_response(_req, _resp), do: {:error, :not_implemented}
  end

  @doc """
  Starts a StreamServer with test-friendly defaults.

  ## Options
  - `:provider_mod` - Provider module (default: MockProvider)
  - `:model` - Model struct (default: test model)
  - `:high_watermark` - Queue size limit for backpressure testing
  - Other StreamServer options

  ## Examples

      server = start_server()
      server = start_server(high_watermark: 2)
      server = start_server(provider_mod: CustomProvider)
  """
  def start_server(opts \\ []) do
    default_opts = [
      provider_mod: MockProvider,
      model: %LLMDB.Model{provider: :test, id: "test-model"}
    ]

    opts = Keyword.merge(default_opts, opts)
    {:ok, server} = StreamServer.start_link(opts)
    server
  end

  @doc """
  Creates a mock HTTP task and attaches it to the StreamServer.

  Returns the task for manual control in tests (e.g., killing to test error handling).

  ## Examples

      server = start_server()
      task = mock_http_task(server)
      Process.exit(task.pid, :kill)  # Simulate HTTP failure
  """
  def mock_http_task(server) do
    task = Task.async(fn -> Process.sleep(:infinity) end)
    StreamServer.attach_http_task(server, task.pid)
    task
  end

  @doc false
  def monitored_consumer(server) do
    {pid, ref} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    :ok = StreamServer.monitor_consumer(server, pid)
    {pid, ref}
  end

  @doc false
  def await_waiting_callers(server, expected_types, timeout \\ 5_000) do
    expected = Enum.sort(expected_types)

    await_state(server, "waiting callers #{inspect(expected)}", timeout, fn state ->
      Enum.sort(Enum.map(state.waiting_callers, & &1.type)) == expected
    end)
  end

  @doc false
  def wait_for_backpressure(server, raw_bytes \\ nil, queue_len \\ 1) do
    await_state(server, "blocked producer with #{queue_len} queued chunks", 1_000, fn state ->
      state.blocked_http_event != nil and :queue.len(state.queue) == queue_len and
        (is_nil(raw_bytes) or state.raw_bytes == raw_bytes)
    end)
  end

  @doc false
  def wait_for_pending_http_call(server) do
    await_state(server, "pending HTTP call", 1_000, fn state ->
      :queue.len(state.pending_http_calls) == 1
    end)
  end

  defp await_state(server, description, timeout, ready?) do
    deadline = System.monotonic_time(:millisecond) + timeout
    check_state(server, description, deadline, ready?)
  end

  defp check_state(server, description, deadline, ready?) do
    cond do
      ready?.(:sys.get_state(server)) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        ExUnit.Assertions.flunk("StreamServer did not register #{description}")

      true ->
        Process.sleep(1)
        check_state(server, description, deadline, ready?)
    end
  end
end

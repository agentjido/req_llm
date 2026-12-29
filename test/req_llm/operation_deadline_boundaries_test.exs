defmodule ReqLLM.OperationDeadlineBoundariesTest do
  @moduledoc """
  Characterizes which phases fall inside `total_timeout` for the non-generation
  operations that #1374 and #1375 will move onto the shared request plan: single and
  batch embeddings, rerank, image generation, speech and transcription. It records
  current behavior, not desired behavior. OCR accepts only Google Vertex OCR models, so
  a probe provider cannot reach it; it is not covered here.

  For each operation, three phases are inside the deadline: namespaced option
  normalization (the provider's `provider_schema/0`), provider preparation
  (`prepare_request/4`) and the transport. Phases before option normalization, such as
  model resolution, are not probed. Generation and evaluation differ: generation starts
  its deadline after option normalization and evaluation after provider preparation
  (see `deadline_boundaries_test.exs`).

  A hook delays one phase past the deadline. Option normalization and preparation run
  in the caller, so their hook waits 20 ms past a 20 ms deadline. The transport races
  the timer in a task, so its hook blocks until the task is killed under a 100 ms
  deadline; a transport outside the deadline would hang the test. A phase inside the
  deadline turns the call into a total timeout; without a delay the same call succeeds
  within 100 ms.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Error.API.Timeout
  alias ReqLLM.Test.ProviderRegistration
  alias ReqLLM.Test.WorkflowHTTP

  @total_timeout 100
  @caller_timeout 20
  @past 20
  @model %{
    provider: :operation_deadline_probe,
    id: "probe-model",
    capabilities: %{embeddings: true, rerank: true}
  }

  defmodule Hooks do
    @moduledoc false
    @table :operation_deadline_boundaries_hooks

    def create_table, do: :ets.new(@table, [:named_table, :public, :set])

    def configure(owner, delays) do
      :ets.delete_all_objects(@table)
      :ets.insert(@table, {:owner, owner})
      Enum.each(delays, fn {phase, ms} -> :ets.insert(@table, {{:delay, phase}, ms}) end)
    end

    def run(phase) do
      if :ets.whereis(@table) != :undefined do
        case :ets.lookup(@table, :owner) do
          [{:owner, owner}] -> send(owner, {:hook, phase})
          [] -> :ok
        end

        case :ets.lookup(@table, {:delay, phase}) do
          [{_key, :block}] -> Process.sleep(:infinity)
          [{_key, ms}] -> Process.sleep(ms)
          [] -> :ok
        end
      end
    end
  end

  defmodule Probe do
    use ReqLLM.Provider,
      id: :operation_deadline_probe,
      default_base_url: "https://deadline.example/v1"

    alias ReqLLM.OperationDeadlineBoundariesTest.Hooks
    alias ReqLLM.Test.WorkflowHTTP

    def provider_schema do
      Hooks.run(:option_normalization)
      NimbleOptions.new!(probe_flag: [type: :boolean])
    end

    def prepare_request(operation, _model, _input, _opts) do
      Hooks.run(:prepare_request)

      {:ok,
       WorkflowHTTP.request(fn request ->
         Hooks.run(:transport)
         {request, %Req.Response{status: 200, body: body(operation)}}
       end)}
    end

    defp body(:embedding), do: %{"data" => [%{"embedding" => [0.25, 0.5]}]}
    defp body(:rerank), do: %{"results" => [%{"index" => 0, "relevance_score" => 0.5}]}
    defp body(:image), do: :image_body
    defp body(:speech), do: <<1, 2, 3>>
    defp body(:transcription), do: %{"text" => "hello"}
  end

  setup_all do
    Hooks.create_table()
    :ok
  end

  setup do
    Hooks.configure(self(), [])
    ProviderRegistration.register_provider(Probe)
    :ok
  end

  @operations [:embed, :embed_batch, :rerank, :generate_image, :speak, :transcribe]

  for operation <- @operations do
    @operation operation

    describe "#{operation}" do
      for phase <- [:option_normalization, :prepare_request, :transport] do
        @phase phase
        @before_transport phase != :transport
        @timeout if @before_transport, do: @caller_timeout, else: @total_timeout

        test "a delay in #{phase} longer than total_timeout is inside the deadline" do
          phase = @phase
          delay = if @before_transport, do: @timeout + @past, else: :block
          Hooks.configure(self(), [{phase, delay}])

          assert {:error, %Timeout{kind: :total, timeout: @timeout}} =
                   call(@operation, @timeout)

          assert_received {:hook, ^phase}

          if @before_transport, do: refute_received({:hook, :transport})
        end
      end

      test "without delays the same call completes inside total_timeout" do
        assert {:ok, _result} = call(@operation, @total_timeout)
        assert_received {:hook, :prepare_request}
        assert_received {:hook, :transport}
      end
    end
  end

  defp options(timeout) do
    [
      api_key: "test-key",
      total_timeout: timeout,
      max_retries: 0,
      provider_options: [probe_flag: true]
    ]
  end

  defp call(:embed, timeout), do: ReqLLM.embed(@model, "hello", options(timeout))
  defp call(:embed_batch, timeout), do: ReqLLM.embed(@model, ["hello"], options(timeout))

  defp call(:rerank, timeout),
    do: ReqLLM.rerank(@model, [query: "rank", documents: ["one"]] ++ options(timeout))

  defp call(:generate_image, timeout),
    do: ReqLLM.generate_image(@model, "a cat", options(timeout))

  defp call(:speak, timeout), do: ReqLLM.speak(@model, "hello", options(timeout))

  defp call(:transcribe, timeout),
    do: ReqLLM.transcribe(@model, {:binary, <<1, 2, 3>>, "audio/mpeg"}, options(timeout))
end

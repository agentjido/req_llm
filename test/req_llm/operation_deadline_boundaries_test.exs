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

  A hook sleeps in one phase for longer than the deadline. A phase inside the deadline
  turns the call into a total timeout; without a delay the same call succeeds. Batch
  embeddings enter through the same `ReqLLM.embed/3` phases as a single embedding, so
  only their transport phase is probed.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Error.API.Timeout
  alias ReqLLM.Test.ProviderRegistration
  alias ReqLLM.Test.WorkflowHTTP

  @total_timeout 400
  @delay @total_timeout + 100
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

  @operations [:embed, :rerank, :generate_image, :speak, :transcribe]

  for operation <- @operations do
    @operation operation

    describe "#{operation}" do
      for phase <- [:option_normalization, :prepare_request, :transport] do
        @phase phase
        @before_transport phase != :transport

        test "a delay in #{phase} longer than total_timeout is inside the deadline" do
          phase = @phase
          Hooks.configure(self(), [{phase, @delay}])

          assert {:error, %Timeout{kind: :total, timeout: @total_timeout}} = call(@operation)
          assert_received {:hook, ^phase}

          if @before_transport, do: refute_received({:hook, :transport})
        end
      end

      test "without delays the same call completes inside total_timeout" do
        assert {:ok, _result} = call(@operation)
        assert_received {:hook, :prepare_request}
        assert_received {:hook, :transport}
      end
    end
  end

  describe "embed_batch" do
    test "a delay in transport longer than total_timeout is inside the deadline" do
      Hooks.configure(self(), transport: @delay)

      assert {:error, %Timeout{kind: :total, timeout: @total_timeout}} = call(:embed_batch)
      assert_received {:hook, :transport}
    end
  end

  defp options do
    [
      api_key: "test-key",
      total_timeout: @total_timeout,
      max_retries: 0,
      provider_options: [probe_flag: true]
    ]
  end

  defp call(:embed), do: ReqLLM.embed(@model, "hello", options())
  defp call(:embed_batch), do: ReqLLM.embed(@model, ["hello"], options())

  defp call(:rerank),
    do: ReqLLM.rerank(@model, [query: "rank", documents: ["one"]] ++ options())

  defp call(:generate_image), do: ReqLLM.generate_image(@model, "a cat", options())
  defp call(:speak), do: ReqLLM.speak(@model, "hello", options())

  defp call(:transcribe),
    do: ReqLLM.transcribe(@model, {:binary, <<1, 2, 3>>, "audio/mpeg"}, options())
end

defmodule ReqLLM.CompactionPlanningTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Response
  alias ReqLLM.Test.WorkflowHTTP

  @moduletag contract: :public_api
  @model %{provider: :compaction_planning_test, id: "custom-compactor"}

  defmodule Provider do
    use ReqLLM.Provider,
      id: :compaction_planning_test,
      default_base_url: "https://compaction.example"

    @impl true
    def prepare_request(operation, model, input, opts) do
      Keyword.fetch!(opts, :prepare).(operation, model, input, opts)
    end

    @impl true
    def decode_response(_request, response), do: {:ok, response.body}
  end

  setup_all do
    ReqLLM.Providers.register!(Provider)
    on_exit(fn -> ReqLLM.Providers.unregister(:compaction_planning_test) end)
  end

  test "returns the compacted response through the planning input" do
    response = %Response{
      model: "custom-compactor",
      id: "cmp_1",
      message: nil,
      context: ReqLLM.Context.new([ReqLLM.Context.user("old")])
    }

    prepare = fn :compact, %LLMDB.Model{id: "custom-compactor"}, _context, opts ->
      assert opts[:operation] == :compact
      {:ok, WorkflowHTTP.request(%HTTPResponse{status: 201, body: response})}
    end

    assert {:ok, %Response{id: "cmp_1"}} =
             ReqLLM.compact_context(@model, "Hello", prepare: prepare)
  end

  test "returns the model resolution error for an unknown model" do
    unknown = "nonexistent_provider:no-such-model"
    {:error, expected} = ReqLLM.model(unknown)

    assert {:error, ^expected} = ReqLLM.compact_context(unknown, "Hello")
  end
end

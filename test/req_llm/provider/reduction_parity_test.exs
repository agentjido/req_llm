defmodule ReqLLM.Provider.ReductionParityTest do
  @moduledoc """
  Pins today's buffered-versus-streamed differences for each protocol family
  with `ReqLLM.Test.ReductionParity`. Each entry is one item of work for the
  V2-09 step of that family: the step removes the entry it makes equal, or
  keeps it as a recorded difference. Every view field that is not listed is
  equal in both paths.

  The second test of each family proves that the `ReqLLM.Provider.Reduction`
  value carries what the streamed path needs: reduced from the same chunks and
  metadata, it projects through today's builder to the same response view.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.Test.StreamExpectations

  @moduletag :capture_log

  for family <- Fixtures.families() do
    @family family

    describe "#{family}" do
      test "buffered and streamed responses differ only in the pinned fields" do
        for scenario <- Fixtures.scenarios() do
          result = ReductionParity.run(@family, scenario)

          assert result.differences == StreamExpectations.differences(@family, scenario),
                 "#{@family} #{scenario}: #{inspect(result.differences, pretty: true)}"
        end
      end

      test "the reduction value projects to the streamed response" do
        for scenario <- Fixtures.scenarios() do
          events = Fixtures.stream_events(@family, scenario)
          opts = Fixtures.scenario_options(scenario)

          {chunks, metadata, model, context} =
            ReductionParity.decode_stream(@family, events, opts)

          reduction =
            Reduction.new(source: :stream, model: model, context: context)
            |> Reduction.reduce(chunks)
            |> Reduction.finish(metadata)

          assert Reduction.chunks(reduction) === chunks
          assert reduction.metadata === metadata
          assert reduction.terminal == :complete
          assert reduction.chunk_count == length(chunks)
          assert reduction.usage == reduction.metadata.usage
          assert reduction.usage_source == :stream
          assert reduction.usage_reports != []

          builder = ResponseBuilder.for_model(model)
          assert {:ok, reduced} = Reduction.builder_response(reduction, builder)
          streamed = ReductionParity.streamed_response(@family, events, opts)
          assert ReductionParity.view(reduced) == ReductionParity.view(streamed)
        end
      end
    end
  end
end

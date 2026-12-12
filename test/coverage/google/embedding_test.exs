defmodule ReqLLM.Coverage.Google.EmbeddingTest do
  @moduledoc """
  Google embedding API feature coverage tests.

  Run with REQ_LLM_FIXTURES_MODE=record to test against live API and record fixtures.
  Otherwise uses fixtures for fast, reliable testing.
  """

  use ReqLLM.ProviderTest.Embedding,
    provider: :google,
    integration: true,
    skip:
      if(
        ReqLLM.Test.Env.fixtures_mode() != :record,
        do:
          "Google embedding coverage uses retired google:text-embedding-004 without recorded fixtures (requires REQ_LLM_FIXTURES_MODE=record)"
      )
end

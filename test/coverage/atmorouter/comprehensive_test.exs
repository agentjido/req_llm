defmodule ReqLLM.Coverage.AtmoRouter.ComprehensiveTest do
  @moduledoc """
  Comprehensive AtmoRouter API feature coverage tests.

  Run with REQ_LLM_FIXTURES_MODE=record to test against the live API and record fixtures.
  Otherwise the tests replay recorded fixtures.
  """

  use ReqLLM.ProviderTest.Comprehensive, provider: :atmorouter
end

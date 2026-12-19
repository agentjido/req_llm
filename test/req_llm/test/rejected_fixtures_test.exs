defmodule ReqLLM.Test.RejectedFixturesTest do
  use ExUnit.Case, async: false
  @moduletag :architecture

  alias ReqLLM.ProviderTest.Comprehensive
  alias ReqLLM.Test.Env

  setup do
    Env.isolate!(
      ~w(REQ_LLM_FIXTURES_MODE REQ_LLM_FIXTURE_REPLAY_ROOT REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK)
    )

    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")

    System.put_env(
      "REQ_LLM_FIXTURE_REPLAY_ROOT",
      Path.expand("../../support/rejected_fixtures", __DIR__)
    )

    System.put_env("REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK", "0")
    :ok
  end

  for scenario <- [:basic, :streaming] do
    test "rejects a truncated Gemini Pro response for #{scenario}" do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          Comprehensive.unquote(scenario)(:google, "google:gemini-pro-latest")
        end

      assert {error.left, error.right} == {:length, :stop}
    end
  end

  test "rejects 101 output tokens for a 100-token Gemini Flash request" do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        Comprehensive.token_limit(:google, "google:gemini-2.0-flash-exp")
      end

    assert {error.left, error.right} == {101, 100}
  end
end

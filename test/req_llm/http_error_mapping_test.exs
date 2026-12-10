defmodule ReqLLM.HTTPErrorMappingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.HTTPErrorMapping

  describe "api_response/1..4" do
    test "matches ReqLLM.Error.API.Response.exception/1 fields and message verbatim" do
      err = HTTPErrorMapping.api_response("Provider error", 502, %{"error" => "bad gateway"})

      expected =
        ResponseError.exception(
          reason: "Provider error",
          status: 502,
          response_body: %{"error" => "bad gateway"}
        )

      assert %{err | stacktrace: nil} == %{expected | stacktrace: nil}
      assert Exception.message(err) == Exception.message(expected)
    end

    test "supports optional status, response_body, and headers" do
      reason_only = HTTPErrorMapping.api_response("Unsupported embedding model family")

      expected_reason_only =
        ResponseError.exception(reason: "Unsupported embedding model family")

      assert %{reason_only | stacktrace: nil} == %{expected_reason_only | stacktrace: nil}

      with_headers =
        HTTPErrorMapping.api_response("Rate limited", 429, "slow down",
          headers: [{"retry-after", "5"}]
        )

      expected_with_headers =
        ResponseError.exception(
          reason: "Rate limited",
          status: 429,
          response_body: "slow down",
          headers: [{"retry-after", "5"}]
        )

      assert %{with_headers | stacktrace: nil} == %{expected_with_headers | stacktrace: nil}
    end
  end
end

defmodule ReqLLM.Providers.AmazonBedrock.STSTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.AmazonBedrock.STS

  describe "assume_role/1 validation" do
    test "returns error when a single required option is missing" do
      complete = [
        role_arn: "arn:aws:iam::123456789012:role/TestRole",
        role_session_name: "test-session",
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      for key <- [:role_arn, :role_session_name, :access_key_id, :secret_access_key] do
        result = STS.assume_role(Keyword.delete(complete, key))

        assert {:error, {:missing_required_options, missing}} = result,
               "expected missing options error without #{key}, got: #{inspect(result)}"

        assert key in missing, "expected #{key} in missing, got: #{inspect(missing)}"
      end
    end

    test "returns error when multiple required options are missing" do
      opts = [
        access_key_id: "AKIATEST"
      ]

      assert {:error, {:missing_required_options, missing}} = STS.assume_role(opts)
      assert :role_arn in missing
      assert :role_session_name in missing
      assert :secret_access_key in missing
    end
  end
end

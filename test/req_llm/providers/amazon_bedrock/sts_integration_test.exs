defmodule ReqLLM.Providers.AmazonBedrock.STSIntegrationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.AmazonBedrock.STS

  @fixture_path "test/support/fixtures/aws_sts/assume_role.json"

  describe "AssumeRole with fixture" do
    test "parses credentials from recorded fixture" do
      # Load fixture
      fixture = File.read!(@fixture_path) |> Jason.decode!()
      xml_response = fixture["response"]["body"]

      # Parse the sanitized XML (should still work)
      assert {:ok, creds} = STS.parse_credentials(xml_response)

      # Verify structure
      assert creds.access_key_id == "ASIAREDACTEDREDACTED"
      assert creds.secret_access_key == "RedactedSecretAccessKey0123456789ABCDEF"
      assert String.starts_with?(creds.session_token, "RedactedSessionToken")
      assert %DateTime{} = creds.expiration
    end
  end
end

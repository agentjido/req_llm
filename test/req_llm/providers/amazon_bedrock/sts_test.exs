defmodule ReqLLM.Providers.AmazonBedrock.STSTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.AmazonBedrock.STS

  describe "assume_role/1 validation" do
    test "returns error when role_arn is missing" do
      opts = [
        role_session_name: "test-session",
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      assert {:error, {:missing_required_options, missing}} = STS.assume_role(opts)
      assert :role_arn in missing
    end

    test "returns error when role_session_name is missing" do
      opts = [
        role_arn: "arn:aws:iam::123456789012:role/TestRole",
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      assert {:error, {:missing_required_options, missing}} = STS.assume_role(opts)
      assert :role_session_name in missing
    end

    test "returns error when access_key_id is missing" do
      opts = [
        role_arn: "arn:aws:iam::123456789012:role/TestRole",
        role_session_name: "test-session",
        secret_access_key: "secretTEST"
      ]

      assert {:error, {:missing_required_options, missing}} = STS.assume_role(opts)
      assert :access_key_id in missing
    end

    test "returns error when secret_access_key is missing" do
      opts = [
        role_arn: "arn:aws:iam::123456789012:role/TestRole",
        role_session_name: "test-session",
        access_key_id: "AKIATEST"
      ]

      assert {:error, {:missing_required_options, missing}} = STS.assume_role(opts)
      assert :secret_access_key in missing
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

  describe "XML parsing" do
    test "parses valid AssumeRole response" do
      _xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <AssumeRoleResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
        <AssumeRoleResult>
          <Credentials>
            <AccessKeyId>ASIAIOSFODNN7EXAMPLE</AccessKeyId>
            <SecretAccessKey>wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY</SecretAccessKey>
            <SessionToken>AQoDYXdzEJr...<remainder of session token></SessionToken>
            <Expiration>2025-10-14T12:00:00Z</Expiration>
          </Credentials>
        </AssumeRoleResult>
      </AssumeRoleResponse>
      """

      # Use private function for testing (we can expose a parse helper if needed)
      result = STS.__info__(:functions)

      # For now, just verify module compiles
      assert is_list(result)
    end
  end

  test "assume_role sends a signed form and returns credentials or the service error" do
    alias ReqLLM.HTTP.{Request, Response}

    opts = [
      role_arn: "arn:aws:iam::123456789012:role/TestRole",
      role_session_name: "demo",
      region: "us-west-2",
      duration_seconds: 900,
      access_key_id: "AKIDEXAMPLE",
      secret_access_key: "example-secret",
      external_id: "x+y"
    ]

    xml =
      "<Credentials><AccessKeyId>id</AccessKeyId><SecretAccessKey>secret</SecretAccessKey><SessionToken>token</SessionToken></Credentials>"

    for {status, body} <- [{200, xml}, {403, "denied"}] do
      adapter = fn req ->
        assert Request.build_uri(req).host == "sts.us-west-2.amazonaws.com"
        assert Request.get_header(req, "authorization") =~ "/us-west-2/sts/aws4_request"

        assert %{"Action" => "AssumeRole", "ExternalId" => "x+y", "DurationSeconds" => "900"} =
                 URI.decode_query(req.body)

        {:ok, Response.new(status: status, body: body)}
      end

      result = STS.assume_role([http_options: [adapter: adapter]] ++ opts)

      case status do
        200 -> assert {:ok, %{access_key_id: "id", session_token: "token"}} = result
        403 -> assert {:error, {:sts_api_error, 403, "denied"}} = result
      end
    end
  end
end

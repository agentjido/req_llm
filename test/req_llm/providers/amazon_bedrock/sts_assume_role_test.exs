defmodule ReqLLM.Providers.AmazonBedrock.STSAssumeRoleTest do
  @moduledoc """
  Tests the signed STS AssumeRole call and the parsing of its XML response.

  `STS.assume_role/1` has no HTTP options, so these tests route Req through a
  `Req.Test` stub with `Req.default_options/1`. They change global Req state and
  therefore run synchronously and restore it on exit.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Providers.AmazonBedrock.STS

  @role_arn "arn:aws:iam::123456789012:role/BedrockAccess"
  @base_opts [
    role_arn: @role_arn,
    role_session_name: "req-llm-test",
    access_key_id: "AKIDEXAMPLE",
    secret_access_key: "example-secret"
  ]

  setup do
    previous = Req.default_options()
    Req.default_options(plug: {Req.Test, __MODULE__})
    on_exit(fn -> Req.default_options(previous) end)
  end

  describe "assume_role/1" do
    test "posts a signed AssumeRole form and returns the temporary credentials" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(self(), {:sts_request, conn, URI.decode_query(body)})
        Plug.Conn.send_resp(conn, 200, response_xml("2026-12-22T12:00:00Z"))
      end)

      assert {:ok, creds} =
               STS.assume_role(
                 @base_opts ++
                   [
                     region: "eu-west-1",
                     duration_seconds: 900,
                     external_id: "ext-123",
                     policy: ~s({"Version":"2012-10-17"})
                   ]
               )

      assert creds == %{
               access_key_id: "ASIATEMPEXAMPLE",
               secret_access_key: "temp-secret",
               session_token: "temp-token",
               expiration: ~U[2026-12-22 12:00:00Z]
             }

      assert_received {:sts_request, conn, form}
      assert conn.method == "POST"
      assert conn.host == "sts.eu-west-1.amazonaws.com"

      assert form == %{
               "Action" => "AssumeRole",
               "Version" => "2011-06-15",
               "RoleArn" => @role_arn,
               "RoleSessionName" => "req-llm-test",
               "DurationSeconds" => "900",
               "ExternalId" => "ext-123",
               "Policy" => ~s({"Version":"2012-10-17"})
             }

      [authorization] = Plug.Conn.get_req_header(conn, "authorization")
      assert authorization =~ "Credential=AKIDEXAMPLE/"
      assert authorization =~ "/eu-west-1/sts/aws4_request"
    end

    test "defaults to us-east-1 and sends only the required parameters" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(self(), {:sts_request, conn.host, URI.decode_query(body)})
        Plug.Conn.send_resp(conn, 200, response_xml("2026-12-22T12:00:00Z"))
      end)

      assert {:ok, _creds} = STS.assume_role(@base_opts)

      assert_received {:sts_request, "sts.us-east-1.amazonaws.com", form}
      assert Map.keys(form) |> Enum.sort() == ~w(Action RoleArn RoleSessionName Version)
    end

    test "returns the STS status and body when AWS rejects the call" do
      error_xml = "<ErrorResponse><Error><Code>AccessDenied</Code></Error></ErrorResponse>"

      Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 403, error_xml) end)

      assert STS.assume_role(@base_opts) == {:error, {:sts_api_error, 403, error_xml}}
    end

    test "returns transport failures as HTTP errors" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))

      assert {:error, {:http_error, %Req.TransportError{reason: :econnrefused}}} =
               STS.assume_role(@base_opts)
    end
  end

  describe "parse_credentials/1" do
    test "leaves the expiration empty when it is missing or not ISO 8601" do
      assert {:ok, %{expiration: nil}} = STS.parse_credentials(response_xml(nil))
      assert {:ok, %{expiration: nil}} = STS.parse_credentials(response_xml("tomorrow"))
    end

    test "rejects a response with an unterminated credential field" do
      xml = "<Credentials><AccessKeyId>ASIA<SecretAccessKey>s</SecretAccessKey></Credentials>"

      assert STS.parse_credentials(xml) ==
               {:error, {:parse_error, "Missing credential fields in response"}}
    end
  end

  defp response_xml(expiration) do
    expiration_element = if expiration, do: "<Expiration>#{expiration}</Expiration>", else: ""

    """
    <AssumeRoleResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
      <AssumeRoleResult>
        <Credentials>
          <AccessKeyId>ASIATEMPEXAMPLE</AccessKeyId>
          <SecretAccessKey>temp-secret</SecretAccessKey>
          <SessionToken>temp-token</SessionToken>
          #{expiration_element}
        </Credentials>
      </AssumeRoleResult>
    </AssumeRoleResponse>
    """
  end
end

defmodule ReqLLM.Providers.AmazonBedrock.AuthenticationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock

  describe "AWS session token support" do
    test "includes session token in signed HTTP request headers" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = Context.new([Context.user("Hello")])
      session_token = "FwoGZXIvYXdzEBYaDHhBTEMPLESessionToken123"

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "us-east-1",
        session_token: session_token
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert %Request{} = request
      assert {:ok, signed_request} = Request.run_before_attempt(request)
      assert Request.get_header(signed_request, "x-amz-security-token") == session_token

      auth_header = Request.get_header(signed_request, "authorization")
      assert auth_header =~ "AWS4-HMAC-SHA256"
      assert auth_header =~ "x-amz-security-token"
    end
  end

  test "the Finch signing path handles query strings, empty bodies and bearer authentication" do
    alias ReqLLM.Providers.AmazonBedrock.{Auth, AWSAuthAdapter}
    base = "https://bedrock-runtime.us-east-1.amazonaws.com"
    credentials = [access_key_id: "AKIDEXAMPLE", secret_access_key: "secret", region: "us-east-1"]
    key = AWSAuthAdapter.from_map(Map.new(credentials))

    for {path, body} <- [{"/model?x=1", nil}, {"/model", "{}"}] do
      req = Finch.build(:post, base <> path, [{"X-Test", "one"}], body)
      signed = Auth.sign_aws_request(req, key, base, :runtime, nil)
      assert signed.body == body || (body == nil and signed.body == "")
      assert Request.get_header(signed.headers, "authorization") =~ "AKIDEXAMPLE/"
      assert Auth.sign_aws_request(req, nil, base, :runtime, nil) == req
      bearer = Auth.sign_aws_request(req, %{api_key: "demo"}, base, :runtime, nil)
      assert Request.get_header(bearer.headers, "authorization") == "Bearer demo"
    end

    req = Request.new(url: base <> "/model", method: :post, body: ["a", "b"])
    signed = Auth.sign_http_request(req, credentials)
    assert signed.body == "ab"
    assert Request.get_header(signed, "authorization") =~ "AKIDEXAMPLE/"
    for invalid <- [nil, [], %{}], do: assert(Auth.sign_http_request(req, invalid) == req)
    assert_raise ArgumentError, fn -> Auth.validate_aws_credentials!(%{api_key: nil}) end
  end
end

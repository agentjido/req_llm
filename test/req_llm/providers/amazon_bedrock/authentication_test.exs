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
end

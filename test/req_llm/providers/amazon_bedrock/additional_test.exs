defmodule ReqLLM.Providers.AmazonBedrock.AdditionalTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Test.Helpers

  describe "response wrapping" do
    test "wraps map in Response struct" do
      data = %{"test" => "value"}
      result = AmazonBedrock.wrap_response(data)
      assert %AmazonBedrock.Response{payload: ^data} = result
    end

    test "doesn't double-wrap Response" do
      already = %AmazonBedrock.Response{payload: %{"test" => true}}
      result = AmazonBedrock.wrap_response(already)
      assert result == already
    end

    test "returns non-maps unchanged" do
      assert AmazonBedrock.wrap_response("test") == "test"
      assert AmazonBedrock.wrap_response(nil) == nil
      assert AmazonBedrock.wrap_response(123) == 123
    end
  end

  describe "model family detection" do
    test "handles anthropic models" do
      models = [
        "anthropic.claude-3-haiku-20240307-v1:0",
        "us.anthropic.claude-3-sonnet-20240229-v1:0",
        "eu.anthropic.claude-opus-4-20250514-v1:0"
      ]

      for model_id <- models do
        model = %LLMDB.Model{
          id: model_id,
          provider: :amazon_bedrock
        }

        context = Context.new([Context.user("test")])

        opts = [
          stream: true,
          access_key_id: "AKIATEST",
          secret_access_key: "secretTEST",
          region: "us-east-1",
          use_converse: false
        ]

        assert {:ok, %Request{} = request} =
                 AmazonBedrock.prepare_request(:chat, model, context, opts)

        assert IO.iodata_to_binary(Helpers.json_iodata(request)) =~ "anthropic_version"
      end
    end

    test "uses Converse API as fallback for models without dedicated formatters" do
      models_without_formatters = [
        "amazon.titan-text-express-v1",
        "cohere.command-text-v14",
        "ai21.jamba-1-5-large-v1:0"
      ]

      for model_id <- models_without_formatters do
        model = %LLMDB.Model{
          id: model_id,
          provider: :amazon_bedrock
        }

        context = Context.new([Context.user("test")])

        opts = [
          stream: true,
          access_key_id: "AKIATEST",
          secret_access_key: "secretTEST"
        ]

        assert {:ok, %Request{} = request} =
                 AmazonBedrock.prepare_request(:chat, model, context, opts)

        assert Request.build_uri(request).path =~ "/converse-stream"
      end
    end
  end

  describe "AWS credential validation" do
    test "accepts valid credentials" do
      model = %LLMDB.Model{
        id: "anthropic.claude-3-haiku-20240307-v1:0",
        provider: :amazon_bedrock
      }

      context = Context.new([Context.user("test")])

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      assert {:ok, %Request{}} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    end
  end

  describe "request building" do
    test "builds streaming request with correct headers" do
      model = %LLMDB.Model{
        id: "anthropic.claude-3-haiku-20240307-v1:0",
        provider: :amazon_bedrock
      }

      context = Context.new([Context.user("Hello")])

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "us-west-2"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      uri = Request.build_uri(request)

      assert uri.scheme == "https"
      assert uri.port == 443
      assert request.method == :post
      assert uri.host == "bedrock-runtime.us-west-2.amazonaws.com"

      assert uri.path ==
               "/model/anthropic.claude-3-haiku-20240307-v1:0/invoke-with-response-stream"

      assert {:ok, signed} = Request.run_before_attempt(request)
      assert Request.get_header(signed, "content-type") == "application/json"
      assert Request.get_header(signed, "accept") == "application/vnd.amazon.eventstream"
      assert Request.get_header(signed, "authorization") =~ "AWS4-HMAC-SHA256"
    end

    test "includes session token when provided" do
      model = %LLMDB.Model{
        id: "anthropic.claude-3-haiku-20240307-v1:0",
        provider: :amazon_bedrock
      }

      context = Context.new([Context.user("Hello")])

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        session_token: "TOKEN123"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert {:ok, signed} = Request.run_before_attempt(request)
      assert Request.get_header(signed, "x-amz-security-token") == "TOKEN123"
    end

    test "formats request body correctly" do
      model = %LLMDB.Model{
        id: "anthropic.claude-3-haiku-20240307-v1:0",
        provider: :amazon_bedrock
      }

      context =
        Context.new([
          Context.system("Be helpful"),
          Context.user("Hello")
        ])

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        max_tokens: 500,
        temperature: 0.7
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      body = Helpers.decoded_request_body(request)
      assert body["anthropic_version"] == "bedrock-2023-05-31"
      assert body["max_tokens"] == 500
      assert body["temperature"] == 0.7
      assert body["system"] == "Be helpful"
      assert [%{"role" => "user", "content" => _}] = body["messages"]
    end
  end
end

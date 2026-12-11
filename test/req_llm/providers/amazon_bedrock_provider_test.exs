defmodule ReqLLM.Providers.AmazonBedrockProviderTest do
  @moduledoc """
  Provider-level tests for AmazonBedrock implementation.

  Tests the provider contract directly without going through Generation layer.
  Focus: prepare_request -> before_attempt -> decode_response pipeline.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.AmazonBedrock

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock

  setup do
    ReqLLM.Test.Env.isolate!([
      "AWS_SECRET_ACCESS_KEY",
      "AWS_BEARER_TOKEN_BEDROCK",
      "AWS_REGION"
    ])

    System.put_env("AWS_ACCESS_KEY_ID", "AKIATESTKEY123")
    System.put_env("AWS_SECRET_ACCESS_KEY", "testSecretKey456")
    System.put_env("AWS_REGION", "us-east-1")
    :ok
  end

  describe "provider contract" do
    test "supported options include AWS-specific keys" do
      supported = AmazonBedrock.supported_provider_options()

      assert :api_key in supported
      assert :access_key_id in supported
      assert :secret_access_key in supported
      assert :session_token in supported
      assert :region in supported

      refute :temperature in supported
      refute :max_tokens in supported

      extended_schema = AmazonBedrock.provider_extended_generation_schema()
      extended_keys = Keyword.keys(extended_schema.schema)
      assert :temperature in extended_keys
      assert :max_tokens in extended_keys
    end
  end

  describe "request preparation & pipeline wiring" do
    test "prepare_request creates configured request for Anthropic models" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        temperature: 0.7,
        max_tokens: 100,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert %Request{} = request

      assert Request.build_uri(request).path ==
               "/model/anthropic.claude-3-haiku-20240307-v1:0/invoke"

      assert request.method == :post

      body = decoded_request_body(request)
      assert body["anthropic_version"] == "bedrock-2023-05-31"
      assert body["max_tokens"] == 100
      assert body["temperature"] == 0.7
    end

    test "prepare_request configures SigV4 before_attempt authentication" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      opts = [
        temperature: 0.5,
        max_tokens: 50,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context_fixture(), opts)

      assert %Request{} = request
      assert is_list(request.before_attempt)
      assert length(request.before_attempt) == 1
      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "authorization") =~ "AWS4-HMAC-SHA256"
      assert request_header(signed, "x-amz-date") != nil
    end

    test "prepare_request with stream: true configures streaming endpoint" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context_fixture(), opts)

      assert %Request{} = request
      assert Request.build_uri(request).path =~ "invoke-with-response-stream"
      assert request_header(request, "accept") == "application/vnd.amazon.eventstream"
    end

    test "uses Converse API as fallback for models without dedicated formatters" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:cohere.command-text-v14")
      context = context_fixture()

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path =~ "/converse"
    end

    test "error handling for missing credentials" do
      System.delete_env("AWS_ACCESS_KEY_ID")
      System.delete_env("AWS_SECRET_ACCESS_KEY")
      System.delete_env("AWS_BEARER_TOKEN_BEDROCK")

      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()
      opts = []

      assert_raise ArgumentError, ~r/AWS credentials required/, fn ->
        AmazonBedrock.prepare_request(:chat, model, context, opts)
      end
    end

    test "API key authentication via environment variable" do
      System.put_env("AWS_BEARER_TOKEN_BEDROCK", "test-api-key-123")

      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [region: "us-east-1"]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert %Request{} = request
      assert Request.build_uri(request).host == "bedrock-runtime.us-east-1.amazonaws.com"

      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "authorization") == "Bearer test-api-key-123"
    end

    test "API key authentication via provider options" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        api_key: "test-api-key-456",
        region: "us-west-2"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert %Request{} = request
      assert Request.build_uri(request).host == "bedrock-runtime.us-west-2.amazonaws.com"

      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "authorization") == "Bearer test-api-key-456"
    end

    test "API key takes precedence over IAM credentials" do
      System.put_env("AWS_ACCESS_KEY_ID", "AKIATEST")
      System.put_env("AWS_SECRET_ACCESS_KEY", "secretTEST")

      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        api_key: "test-api-key-789",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "authorization") == "Bearer test-api-key-789"
    end

    test "uses region from options" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "eu-west-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    end

    test "includes session token when provided via streaming" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        session_token: "TOKEN123"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "x-amz-security-token") == "TOKEN123"
    end
  end

  describe "streaming support" do
    test "prepare_request with stream: true builds proper HTTP request" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        stream: true,
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "us-west-2"
      ]

      assert {:ok, %Request{} = request} =
               AmazonBedrock.prepare_request(:chat, model, context, opts)

      uri = Request.build_uri(request)
      assert uri.scheme == "https"
      assert uri.host == "bedrock-runtime.us-west-2.amazonaws.com"
      assert uri.path =~ "invoke-with-response-stream"
      assert request.method == :post

      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "accept") == "application/vnd.amazon.eventstream"
      assert request_header(signed, "content-type") == "application/json"
      assert request_header(signed, "authorization") =~ "AWS4-HMAC-SHA256"
    end

    test "prepare_request with stream: true and API key authentication" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = context_fixture()

      opts = [
        stream: true,
        api_key: "test-api-key-streaming-123",
        region: "us-west-2"
      ]

      assert {:ok, %Request{} = request} =
               AmazonBedrock.prepare_request(:chat, model, context, opts)

      uri = Request.build_uri(request)
      assert uri.scheme == "https"
      assert uri.host == "bedrock-runtime.us-west-2.amazonaws.com"
      assert uri.path =~ "invoke-with-response-stream"
      assert request.method == :post

      assert {:ok, signed} = Request.run_before_attempt(request)
      assert request_header(signed, "accept") == "application/vnd.amazon.eventstream"
      assert request_header(signed, "content-type") == "application/json"
      assert request_header(signed, "authorization") == "Bearer test-api-key-streaming-123"
    end
  end

  describe "response handling" do
    test "extract_usage delegates to formatter" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      body = %{
        "usage" => %{
          "input_tokens" => 42,
          "output_tokens" => 100
        }
      }

      assert {:ok, usage} = AmazonBedrock.extract_usage(body, model)
      assert usage["input_tokens"] == 42
      assert usage["output_tokens"] == 100
    end

    test "wrap_response handles Response struct" do
      response = %AmazonBedrock.Response{payload: %{"data" => "test"}}
      assert AmazonBedrock.wrap_response(response) == response
    end

    test "wrap_response wraps maps" do
      data = %{"test" => "value"}
      wrapped = AmazonBedrock.wrap_response(data)
      assert %AmazonBedrock.Response{payload: ^data} = wrapped
    end
  end

  describe "ResponseBuilder - streaming reasoning_details extraction" do
    alias ReqLLM.Provider.Defaults.ResponseBuilder

    test "extracts reasoning_details from thinking chunks for Anthropic models" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = %ReqLLM.Context{messages: []}

      thinking_meta = %{
        provider: :anthropic,
        format: "anthropic-thinking-v1",
        encrypted?: false,
        provider_data: %{"type" => "thinking"}
      }

      chunks = [
        ReqLLM.StreamChunk.thinking("Let me analyze this step by step", thinking_meta),
        ReqLLM.StreamChunk.thinking("Considering all factors", thinking_meta),
        ReqLLM.StreamChunk.text("The answer is 42.")
      ]

      metadata = %{finish_reason: :stop}

      {:ok, response} =
        ResponseBuilder.build_response(chunks, metadata, context: context, model: model)

      assert response.message.reasoning_details != nil
      assert length(response.message.reasoning_details) == 2

      [first, second] = response.message.reasoning_details
      assert %ReqLLM.Message.ReasoningDetails{} = first
      assert first.text == "Let me analyze this step by step"
      assert first.provider == :anthropic
      assert first.format == "anthropic-thinking-v1"
      assert first.index == 0

      assert second.text == "Considering all factors"
      assert second.index == 1
    end
  end

  describe "Sync flow - reasoning_details extraction" do
    alias ReqLLM.Providers.AmazonBedrock.Anthropic, as: BedrockAnthropic

    test "extracts reasoning_details from Anthropic response on Bedrock (sync flow)" do
      anthropic_response_body = %{
        "id" => "msg_01XFDUDYJgAACzvnptvVoYEL",
        "type" => "message",
        "role" => "assistant",
        "model" => "anthropic.claude-3-haiku-20240307-v1:0",
        "content" => [
          %{"type" => "thinking", "thinking" => "Let me think about this carefully"},
          %{"type" => "thinking", "thinking" => "Analyzing the problem"},
          %{"type" => "text", "text" => "Here is the answer."}
        ],
        "stop_reason" => "end_turn",
        "usage" => %{
          "input_tokens" => 15,
          "output_tokens" => 45
        }
      }

      {:ok, response} = BedrockAnthropic.parse_response(anthropic_response_body, [])

      assert response.message.reasoning_details != nil
      assert length(response.message.reasoning_details) == 2

      [first, second] = response.message.reasoning_details
      assert first.text == "Let me think about this carefully"
      assert first.provider == :anthropic
      assert first.format == "anthropic-thinking-v1"
      assert first.index == 0

      assert second.text == "Analyzing the problem"
      assert second.index == 1
    end

    test "preserves signature from thinking content (sync flow)" do
      anthropic_response_body = %{
        "id" => "msg_01XFDUDYJgAACzvnptvVoYEL",
        "type" => "message",
        "role" => "assistant",
        "model" => "anthropic.claude-3-haiku-20240307-v1:0",
        "content" => [
          %{"type" => "thinking", "thinking" => "Encrypted thought", "signature" => "sig-abc123"},
          %{"type" => "text", "text" => "Response."}
        ],
        "stop_reason" => "end_turn",
        "usage" => %{
          "input_tokens" => 10,
          "output_tokens" => 30
        }
      }

      {:ok, response} = BedrockAnthropic.parse_response(anthropic_response_body, [])

      assert response.message.reasoning_details != nil
      [first] = response.message.reasoning_details
      assert first.signature == "sig-abc123"
    end

    test "returns nil reasoning_details when no thinking content (sync flow)" do
      anthropic_response_body = %{
        "id" => "msg_01XFDUDYJgAACzvnptvVoYEL",
        "type" => "message",
        "role" => "assistant",
        "model" => "anthropic.claude-3-haiku-20240307-v1:0",
        "content" => [
          %{"type" => "text", "text" => "Just a simple response."}
        ],
        "stop_reason" => "end_turn",
        "usage" => %{
          "input_tokens" => 10,
          "output_tokens" => 15
        }
      }

      {:ok, response} = BedrockAnthropic.parse_response(anthropic_response_body, [])

      assert response.message.reasoning_details == nil
    end
  end

  describe "inference profile prefix preservation" do
    test "global prefix is preserved in URL when model spec includes it" do
      {:ok, model} = ReqLLM.model("amazon_bedrock:global.anthropic.claude-opus-4-6-v1")
      context = context_fixture()

      opts = [
        api_key: "test-api-key",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path ==
               "/model/global.anthropic.claude-opus-4-6-v1/invoke"
    end

    test "global prefix is preserved for Claude Sonnet 4.6" do
      {:ok, model} = ReqLLM.model("amazon_bedrock:global.anthropic.claude-sonnet-4-6")
      context = context_fixture()

      opts = [
        api_key: "test-api-key",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert model.provider == :amazon_bedrock
      assert model.provider_model_id == "global.anthropic.claude-sonnet-4-6"

      assert Request.build_uri(request).path ==
               "/model/global.anthropic.claude-sonnet-4-6/invoke"
    end

    test "us prefix is preserved in URL when model spec includes it" do
      {:ok, model} =
        ReqLLM.model("amazon_bedrock:us.anthropic.claude-opus-4-1-20250805-v1:0")

      context = context_fixture()

      opts = [
        api_key: "test-api-key",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path ==
               "/model/us.anthropic.claude-opus-4-1-20250805-v1:0/invoke"
    end

    test "model without prefix still works normally" do
      {:ok, model} =
        ReqLLM.model("amazon_bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      context = context_fixture()

      opts = [
        api_key: "test-api-key",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path ==
               "/model/anthropic.claude-3-haiku-20240307-v1:0/invoke"
    end

    test "global prefix is preserved in streaming URL" do
      {:ok, model} = ReqLLM.model("amazon_bedrock:global.anthropic.claude-opus-4-6-v1")
      context = context_fixture()

      opts = [
        stream: true,
        api_key: "test-api-key",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path ==
               "/model/global.anthropic.claude-opus-4-6-v1/invoke-with-response-stream"
    end

    test "provider_model_id is set to prefixed ID after model resolution" do
      {:ok, model} = ReqLLM.model("amazon_bedrock:global.anthropic.claude-opus-4-6-v1")

      assert model.provider_model_id == "global.anthropic.claude-opus-4-6-v1"
    end

    test "model without prefix has original provider_model_id" do
      {:ok, model} =
        ReqLLM.model("amazon_bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      effective_id = model.provider_model_id || model.id
      assert effective_id == "anthropic.claude-3-haiku-20240307-v1:0"
    end

    test "non-Bedrock alias resolution does not set provider_model_id" do
      {:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")

      assert model.id == "claude-haiku-4-5-20251001"
      assert is_nil(model.provider_model_id)
    end
  end
end

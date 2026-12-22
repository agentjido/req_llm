defmodule ReqLLM.Providers.AmazonBedrock.ProviderCallbacksTest do
  @moduledoc """
  Tests Bedrock provider callbacks: operation and provider validation, model ID
  normalization, stream event dispatch, usage extraction and catalog shapes.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.{Context, Providers.AmazonBedrock, StreamChunk}

  @creds [access_key_id: "AKIATEST", secret_access_key: "secretTEST", region: "us-east-1"]

  describe "prepare_request/4" do
    test "rejects operations Bedrock does not support" do
      model = ReqLLM.model!("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               AmazonBedrock.prepare_request(:rerank, model, "query", @creds)

      assert parameter =~ "operation: :rerank not supported by Bedrock provider"
    end

    test "fails on a model ID without a family prefix" do
      model = ReqLLM.model!(%{provider: :amazon_bedrock, id: "llama3"})
      context = Context.new([Context.user("Hi")])

      error =
        assert_raise ArgumentError, fn ->
          AmazonBedrock.prepare_request(:chat, model, context, @creds)
        end

      assert error.message =~ "Unsupported model family for: llama3"
    end
  end

  describe "attach/3 and attach_embedding/3" do
    test "reject a model from another provider" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        AmazonBedrock.attach(Req.new(), model, @creds)
      end

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        AmazonBedrock.attach_embedding(Req.new(), model, @creds ++ [text: "x"])
      end
    end

    test "raise the resolution error for an invalid model spec" do
      for attach <- [&AmazonBedrock.attach/3, &AmazonBedrock.attach_embedding/3] do
        error =
          assert_raise ReqLLM.Error.Validation.Error, fn ->
            attach.(Req.new(), %{provider: :amazon_bedrock}, @creds)
          end

        assert error.tag == :invalid_model_spec

        error =
          assert_raise ReqLLM.Error.Invalid.Provider, fn ->
            attach.(Req.new(), "not-a-provider:model", @creds)
          end

        assert Exception.message(error) =~ "Unknown provider in model specification"
      end
    end
  end

  describe "request validation" do
    test "requires a guardrail version with a guardrail identifier on InvokeModel" do
      model = ReqLLM.model!("amazon-bedrock:meta.llama3-8b-instruct-v1:0")
      context = Context.new([Context.user("Hi")])
      opts = @creds ++ [provider_options: [guardrail_identifier: "gr-123"]]

      error =
        assert_raise ArgumentError, fn ->
          AmazonBedrock.prepare_request(:chat, model, context, opts)
        end

      assert error.message == "guardrail_version is required when guardrail_identifier is set"
    end

    test "rejects an API key that is not a string" do
      model = ReqLLM.model!("amazon-bedrock:meta.llama3-8b-instruct-v1:0")
      context = Context.new([Context.user("Hi")])

      error =
        assert_raise ArgumentError, fn ->
          AmazonBedrock.prepare_request(:chat, model, context, api_key: 12_345)
        end

      assert error.message == "API key must be a non-empty string"
    end
  end

  describe "normalize_model_id/1" do
    test "strips cross-region inference profile prefixes for metadata lookup" do
      assert AmazonBedrock.normalize_model_id("us.anthropic.claude-sonnet-4-5") ==
               "anthropic.claude-sonnet-4-5"

      assert AmazonBedrock.normalize_model_id("global.cohere.embed-v4:0") == "cohere.embed-v4:0"
      assert AmazonBedrock.normalize_model_id("anthropic.claude-3") == "anthropic.claude-3"
      assert AmazonBedrock.normalize_model_id("meta.llama3-8b") == "meta.llama3-8b"
    end
  end

  describe "decode_stream_event/2" do
    setup do
      %{model: ReqLLM.model!("amazon-bedrock:meta.llama3-8b-instruct-v1:0")}
    end

    test "turns a stream exception into a terminal error chunk", %{model: model} do
      payload = %{"message" => "Too many tokens"}

      assert [%StreamChunk{type: :meta, metadata: meta}] =
               AmazonBedrock.decode_stream_event(
                 %{exception: "throttlingException", payload: payload},
                 model
               )

      assert meta.finish_reason == :error
      assert meta.terminal? == true
      assert meta.error.reason == "Too many tokens"
      assert meta.error.provider_code == "throttlingException"
    end

    test "decodes an OpenAI-compatible data event", %{model: model} do
      event = %{data: %{"choices" => [%{"index" => 0, "delta" => %{"content" => "Hi"}}]}}

      assert [%StreamChunk{type: :content, text: "Hi"}] =
               AmazonBedrock.decode_stream_event(event, model)
    end

    test "ignores events that are not maps", %{model: model} do
      assert AmazonBedrock.decode_stream_event("noise", model) == []
      assert AmazonBedrock.decode_stream_event("noise", model, %{seen: 1}) == {[], %{seen: 1}}
    end
  end

  describe "decode_stream_event/3 on Mantle chat completions" do
    test "decodes usage-only data events through the OpenAI decoder" do
      model = ReqLLM.model!("amazon-bedrock:openai.gpt-oss-120b")
      event = %{data: %{"usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2}}}

      assert {chunks, :state} = AmazonBedrock.decode_stream_event(event, model, :state)

      assert Enum.any?(chunks, fn
               %StreamChunk{type: :meta, metadata: %{usage: usage}} ->
                 usage.input_tokens == 3 and usage.output_tokens == 2

               _ ->
                 false
             end)
    end
  end

  describe "extract_usage/2" do
    test "rejects a body that is not a map" do
      model = ReqLLM.model!("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      assert AmazonBedrock.extract_usage("raw", model) == {:error, :invalid_body}
    end
  end

  describe "Mantle catalog shapes" do
    test "a chat or chat_completions shape keeps a GPT-5 model on chat completions" do
      context = Context.new([Context.user("Hi")])
      opts = @creds ++ [provider_options: [endpoint: :mantle]]

      for shape <- ["chat_completions", "chat"] do
        model =
          ReqLLM.model!(%{
            provider: :amazon_bedrock,
            id: "openai.gpt-5.6-terra",
            extra: %{"provider" => %{"shape" => shape}}
          })

        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        assert request.url.path == "/openai/v1/chat/completions"
      end
    end
  end

  describe "thinking_constraints/0" do
    test "requires temperature 1.0 and room above the low thinking budget" do
      assert AmazonBedrock.thinking_constraints() == %{
               required_temperature: 1.0,
               min_max_tokens: 4001
             }
    end
  end

  describe "credential_missing?/1" do
    test "recognizes only the missing AWS credentials error" do
      assert AmazonBedrock.credential_missing?(%ArgumentError{
               message: "AWS credentials required for Bedrock. Please provide"
             })

      refute AmazonBedrock.credential_missing?(%ArgumentError{message: "bad argument"})
      refute AmazonBedrock.credential_missing?(:timeout)
    end
  end

  describe "decode_response/1 formatter errors" do
    test "wraps a body the formatter cannot parse in an API response error" do
      model = ReqLLM.model!("amazon-bedrock:openai.gpt-oss-120b")
      context = Context.new([Context.user("Hi")])
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, @creds)
      body = %{"id" => "chatcmpl-1", "object" => "chat.completion"}

      {_request, error} =
        AmazonBedrock.decode_response({request, %Req.Response{status: 200, body: body}})

      assert %ReqLLM.Error.API.Response{status: 200, response_body: ^body} = error
      assert error.reason == "Invalid OpenAI response format"
    end

    test "reports an empty choices list" do
      model = ReqLLM.model!("amazon-bedrock:openai.gpt-oss-120b")
      context = Context.new([Context.user("Hi")])
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, @creds)

      {_request, error} =
        AmazonBedrock.decode_response(
          {request, %Req.Response{status: 200, body: %{"choices" => []}}}
        )

      assert error.reason == "Empty choices array"
    end
  end
end

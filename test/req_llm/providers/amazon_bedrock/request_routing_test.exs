defmodule ReqLLM.Providers.AmazonBedrock.RequestRoutingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Test.Helpers

  @arn "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/abcdef123456"
  @encoded_arn "arn%3Aaws%3Abedrock%3Aus-east-1%3A123456789012" <>
                 "%3Aapplication-inference-profile%2Fabcdef123456"

  describe "prepare_request/4 HTTP transport configuration" do
    test "builds a ReqLLM.HTTP.Request with provider metadata and transport defaults" do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = Context.new([Context.user("Hello")])

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "us-east-1"
      ]

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert %Request{method: :post} = request
      assert Request.get_private(request, :provider_mod) == AmazonBedrock
      assert is_integer(request.options[:receive_timeout])
      assert request.options[:receive_timeout] > 0
      assert is_list(request.before_attempt)
    end
  end

  describe "application inference profile ARNs" do
    setup do
      {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: @arn})
      context = Context.new([Context.user("Hello")])

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "us-east-1"
      ]

      {:ok, model: model, context: context, opts: opts}
    end

    test "routes through the Converse API as one encoded path segment", %{
      model: model,
      context: context,
      opts: opts
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path == "/model/#{@encoded_arn}/converse"
      assert Request.get_private(request, :use_converse) == true
      assert %{"messages" => [%{"role" => "user"}]} = Helpers.decoded_request_body(request)
    end

    test "streams through converse-stream", %{model: model, context: context, opts: opts} do
      stream_opts = Keyword.put(opts, :stream, true)
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

      assert Request.build_uri(request).path == "/model/#{@encoded_arn}/converse-stream"
    end

    test "leaves other model ids unencoded", %{context: context, opts: opts} do
      {:ok, model} = ReqLLM.model("amazon-bedrock:us.anthropic.claude-3-haiku-20240307-v1:0")
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path ==
               "/model/us.anthropic.claude-3-haiku-20240307-v1:0/invoke"
    end
  end

  describe "inference_profile_arn option" do
    setup do
      {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")
      context = Context.new([Context.user("Hello")])

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "us-east-1",
        provider_options: [inference_profile_arn: @arn]
      ]

      {:ok, model: model, context: context, opts: opts}
    end

    test "calls the profile while the model keeps its family and pricing", %{
      model: model,
      context: context,
      opts: opts
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path == "/model/#{@encoded_arn}/invoke"
      assert Request.get_private(request, :model_id) == "anthropic.claude-3-haiku-20240307-v1:0"
      assert Request.get_private(request, :model_family) == "anthropic"
    end

    test "takes the Converse API through the profile", %{
      model: model,
      context: context,
      opts: opts
    } do
      opts = Keyword.update!(opts, :provider_options, &Keyword.put(&1, :use_converse, true))
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path == "/model/#{@encoded_arn}/converse"
    end

    test "streams through the profile", %{model: model, context: context, opts: opts} do
      stream_opts = Keyword.put(opts, :stream, true)
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

      assert Request.build_uri(request).path ==
               "/model/#{@encoded_arn}/invoke-with-response-stream"
    end

    test "names the likely cause of a native 400 through the profile", %{
      model: model,
      context: context,
      opts: opts
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      rejected =
        Helpers.http_response(400, %{
          "message" => "Malformed input request: 4 schema violations found"
        })

      assert {:error, %ReqLLM.Error.API.Response{status: 400} = error} =
               AmazonBedrock.decode_response(request, rejected)

      assert error.reason =~ "built in anthropic.claude-3-haiku-20240307-v1:0's native format"
      assert error.reason =~ "the profile serves another model"
    end

    test "leaves a Converse 400 and a profile-less 400 alone", %{
      model: model,
      context: context,
      opts: opts
    } do
      rejected = Helpers.http_response(400, %{"message" => "Malformed input request"})
      converse = Keyword.update!(opts, :provider_options, &Keyword.put(&1, :use_converse, true))

      for opts <- [converse, Keyword.delete(opts, :provider_options)] do
        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        assert {:error, error} = AmazonBedrock.decode_response(request, rejected)

        assert error.reason == "Bedrock API error"
      end
    end

    test "embeds through the profile", %{opts: opts} do
      {:ok, model} = ReqLLM.model("amazon-bedrock:cohere.embed-english-v3")
      {:ok, request} = AmazonBedrock.prepare_request(:embedding, model, "Hello", opts)

      assert Request.build_uri(request).path == "/model/#{@encoded_arn}/invoke"
    end
  end
end

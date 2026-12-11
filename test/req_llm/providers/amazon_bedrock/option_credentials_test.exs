defmodule ReqLLM.Providers.AmazonBedrock.OptionCredentialsTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Test.Helpers

  @env [
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_BEARER_TOKEN_BEDROCK"
  ]

  setup do
    original = Map.new(@env, &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(original, &restore_env/1) end)

    System.put_env("AWS_ACCESS_KEY_ID", "AKIAENV")
    System.put_env("AWS_SECRET_ACCESS_KEY", "envSecret")
    System.put_env("AWS_REGION", "us-east-1")
    System.delete_env("AWS_DEFAULT_REGION")
    System.delete_env("AWS_SESSION_TOKEN")
    System.delete_env("AWS_BEARER_TOKEN_BEDROCK")

    {:ok, model} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

    nested_iam = [
      access_key_id: "AKIANESTED",
      secret_access_key: "nestedSecret",
      session_token: "nested-session-token"
    ]

    {:ok, model: model, context: Context.new([Context.user("Hello")]), nested_iam: nested_iam}
  end

  test "region option wins over AWS_REGION with environment credentials", %{
    model: model,
    context: context
  } do
    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, region: "eu-west-1")
    authorization = authorization(sign(request))

    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert authorization =~ "AKIAENV/"
    assert authorization =~ "/eu-west-1/bedrock/aws4_request"
  end

  test "provider_options region wins over AWS_REGION when streaming", %{
    model: model,
    context: context
  } do
    opts = [stream: true, provider_options: [region: "eu-west-1"]]

    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    authorization = authorization(sign(request))

    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert authorization =~ "AKIAENV/"
    assert authorization =~ "/eu-west-1/bedrock/aws4_request"
  end

  test "uses credentials given in provider_options", %{
    model: model,
    context: context,
    nested_iam: nested_iam
  } do
    {:ok, api_key_request} =
      AmazonBedrock.prepare_request(:chat, model, context,
        provider_options: [api_key: "nested-api-key"]
      )

    assert authorization(sign(api_key_request)) == "Bearer nested-api-key"

    {:ok, iam_request} =
      AmazonBedrock.prepare_request(:chat, model, context, provider_options: nested_iam)

    signed = sign(iam_request)

    assert authorization(signed) =~ "AWS4-HMAC-SHA256 Credential=AKIANESTED/"
    assert Request.get_header(signed, "x-amz-security-token") == "nested-session-token"
  end

  test "uses credentials given in provider_options when streaming", %{
    model: model,
    context: context,
    nested_iam: nested_iam
  } do
    {:ok, api_key_request} =
      AmazonBedrock.prepare_request(:chat, model, context,
        stream: true,
        provider_options: [api_key: "nested-api-key"]
      )

    assert authorization(sign(api_key_request)) == "Bearer nested-api-key"

    {:ok, iam_request} =
      AmazonBedrock.prepare_request(:chat, model, context,
        stream: true,
        provider_options: nested_iam
      )

    signed = sign(iam_request)

    assert authorization(signed) =~ "AWS4-HMAC-SHA256 Credential=AKIANESTED/"
    assert Request.get_header(signed, "x-amz-security-token") == "nested-session-token"
  end

  test "reads credentials from a string-keyed provider_options map", %{
    model: model,
    context: context
  } do
    opts = [provider_options: %{"api_key" => "map-api-key", "region" => "eu-west-1"}]

    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert authorization(sign(request)) == "Bearer map-api-key"
  end

  test "reads credentials from a namespaced provider_options map", %{
    model: model,
    context: context
  } do
    opts = [
      provider_options: %{
        "amazon_bedrock" => %{"api_key" => "namespaced-api-key", "region" => "eu-west-1"}
      }
    ]

    stream_opts = Keyword.put(opts, :stream, true)
    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert authorization(sign(request)) == "Bearer namespaced-api-key"
    assert Request.build_uri(stream).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert authorization(sign(stream)) == "Bearer namespaced-api-key"
  end

  test "preserves environment region fallback and session tokens", %{
    model: model,
    context: context
  } do
    System.put_env("AWS_SESSION_TOKEN", "env-session-token")

    for {aws_region, default_region, expected_region} <- [
          {"eu-central-1", "eu-west-1", "eu-central-1"},
          {nil, "eu-west-1", "eu-west-1"},
          {nil, nil, "us-east-1"}
        ] do
      restore_env({"AWS_REGION", aws_region})
      restore_env({"AWS_DEFAULT_REGION", default_region})

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, [])
      {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream: true)
      signed = sign(request)
      signed_stream = sign(stream)

      assert Request.build_uri(request).host ==
               "bedrock-runtime.#{expected_region}.amazonaws.com"

      assert Request.build_uri(stream).host == Request.build_uri(request).host
      assert authorization(signed) =~ "/#{expected_region}/bedrock/aws4_request"
      assert authorization(signed_stream) =~ "/#{expected_region}/bedrock/aws4_request"
      assert Request.get_header(signed, "x-amz-security-token") == "env-session-token"
      assert Request.get_header(signed_stream, "x-amz-security-token") == "env-session-token"
    end
  end

  test "explicit IAM credentials win over an environment bearer token", %{
    model: model,
    context: context,
    nested_iam: nested_iam
  } do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "env-api-key")
    opts = [provider_options: [amazon_bedrock: Keyword.put(nested_iam, :region, "eu-west-1")]]
    stream_opts = Keyword.put(opts, :stream, true)

    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
    credential = "Credential=AKIANESTED/"

    assert authorization(sign(request)) =~ credential
    assert authorization(sign(stream)) =~ credential
    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert Request.build_uri(stream).host == Request.build_uri(request).host
  end

  test "top-level IAM credentials and region win over nested values", %{
    model: model,
    context: context,
    nested_iam: nested_iam
  } do
    opts = [
      access_key_id: "AKIATOPLEVEL",
      secret_access_key: "topLevelSecret",
      session_token: "top-level-session-token",
      region: "eu-central-1",
      provider_options: Keyword.put(nested_iam, :region, "eu-west-1")
    ]

    stream_opts = Keyword.put(opts, :stream, true)
    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
    signed = sign(request)
    signed_stream = sign(stream)

    assert Request.build_uri(request).host == "bedrock-runtime.eu-central-1.amazonaws.com"
    assert Request.build_uri(stream).host == Request.build_uri(request).host
    assert authorization(signed) =~ "Credential=AKIATOPLEVEL/"
    assert authorization(signed_stream) =~ "Credential=AKIATOPLEVEL/"
    assert Request.get_header(signed, "x-amz-security-token") == "top-level-session-token"
    assert Request.get_header(signed_stream, "x-amz-security-token") == "top-level-session-token"
  end

  test "top-level API key wins over nested credentials", %{
    model: model,
    context: context,
    nested_iam: nested_iam
  } do
    opts = [
      api_key: "top-level-api-key",
      provider_options: Keyword.put(nested_iam, :api_key, "nested-api-key")
    ]

    stream_opts = Keyword.put(opts, :stream, true)
    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

    assert authorization(sign(request)) == "Bearer top-level-api-key"
    assert authorization(sign(stream)) == "Bearer top-level-api-key"
  end

  test "region option wins with an environment bearer token", %{model: model, context: context} do
    System.put_env("AWS_BEARER_TOKEN_BEDROCK", "env-api-key")
    opts = [provider_options: [region: "eu-west-1"]]
    stream_opts = Keyword.put(opts, :stream, true)

    {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
    {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert Request.build_uri(stream).host == Request.build_uri(request).host
    assert authorization(sign(request)) == "Bearer env-api-key"
    assert authorization(sign(stream)) == "Bearer env-api-key"
  end

  test "embedding requests use nested credentials and explicit regions", %{
    nested_iam: nested_iam
  } do
    model = ReqLLM.model!("amazon_bedrock:cohere.embed-english-v3")

    for credentials <- [[], nested_iam] do
      opts = [provider_options: [amazon_bedrock: Keyword.put(credentials, :region, "eu-west-1")]]

      {:ok, request} = AmazonBedrock.prepare_request(:embedding, model, "Hello", opts)
      signed = sign(request)
      access_key = credentials[:access_key_id] || "AKIAENV"

      assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
      assert authorization(signed) =~ "Credential=#{access_key}/"
      assert authorization(signed) =~ "/eu-west-1/bedrock/aws4_request"
      assert Helpers.decoded_request_body(request)["texts"] == ["Hello"]
    end

    {:ok, request} =
      AmazonBedrock.prepare_request(:embedding, model, "Hello",
        provider_options: %{"api_key" => "embedding-api-key", "region" => "eu-west-1"}
      )

    assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
    assert authorization(sign(request)) == "Bearer embedding-api-key"
  end

  test "a region option does not bypass missing credential errors", %{
    model: model,
    context: context
  } do
    System.delete_env("AWS_ACCESS_KEY_ID")
    System.delete_env("AWS_SECRET_ACCESS_KEY")
    opts = [provider_options: [region: "eu-west-1"]]
    stream_opts = Keyword.put(opts, :stream, true)

    assert_raise ArgumentError, ~r/AWS credentials required/, fn ->
      AmazonBedrock.prepare_request(:chat, model, context, opts)
    end

    assert_raise ArgumentError, ~r/AWS credentials required/, fn ->
      AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
    end
  end

  defp sign(%Request{} = request) do
    {:ok, signed} = Request.run_before_attempt(request)
    signed
  end

  defp authorization(%Request{} = request) do
    Request.get_header(request, "authorization")
  end

  defp restore_env({name, nil}), do: System.delete_env(name)
  defp restore_env({name, value}), do: System.put_env(name, value)
end

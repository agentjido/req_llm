defmodule ReqLLM.Providers.Anthropic.AuthenticationTest do
  @moduledoc """
  Tests Anthropic API-key authentication and subscription OAuth request shaping.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Anthropic, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Anthropic

  describe "request preparation & authentication" do
    test "prepare_request configures API-key authentication headers" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
      opts = [temperature: 0.5, max_tokens: 50]

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, "Hello", opts)

      assert request_header(request, "x-api-key") != nil
      assert request_header(request, "anthropic-version") != nil
      assert request_header(request, "content-type") == "application/json"
    end

    test "prepare_request uses custom api_key option" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
      custom_key = "custom_api_key_123"

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, "Hello", api_key: custom_key)

      assert request_header(request, "x-api-key") == custom_key
    end

    test "prepare_request supports oauth access_token auth" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
      oauth_token = "oauth-anthropic-token-123"

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, "Hello",
                 provider_options: [auth_mode: :oauth, access_token: oauth_token]
               )

      assert request_header(request, "authorization") == "Bearer #{oauth_token}"
      assert request_header(request, "x-api-key") == nil
      assert request_header(request, "user-agent") == nil
      assert request_header(request, "x-app") == nil
      assert request_header(request, "anthropic-beta") == nil
      assert Request.build_uri(request).query == nil
    end

    test "prepare_request supports Claude subscription OAuth compatibility" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")
      oauth_token = "oauth-anthropic-token-123"

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, "Hello",
                 provider_options: [
                   auth_mode: :oauth,
                   access_token: oauth_token,
                   with_claude_subscription: true
                 ]
               )

      assert request_header(request, "authorization") == "Bearer #{oauth_token}"
      assert request_header(request, "x-api-key") == nil
      assert request_header(request, "user-agent") == "claude-cli/2.1.322 (external, cli)"
      assert request_header(request, "x-app") == "claude-code"

      assert request_header(request, "anthropic-beta") ==
               "oauth-2025-04-20,interleaved-thinking-2025-05-14"

      assert query_param(request, "beta") == "true"
    end

    test "build_body shapes oauth requests for Claude subscription tokens" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system("You are helpful."),
          ReqLLM.Context.user("Hello from oauth")
        ])

      decoded =
        Anthropic.build_body(:chat, model, context,
          credential: %{kind: :oauth_access_token, token: "oauth-token"},
          with_claude_subscription: true
        )
        |> decoded_request_body()

      [billing_block, identity_block, original_system_block] = decoded["system"]

      assert String.starts_with?(
               billing_block["text"],
               "x-anthropic-billing-header: cc_version=2.1.322."
             )

      assert String.contains?(billing_block["text"], "cc_entrypoint=sdk-cli;")
      assert String.contains?(billing_block["text"], "cch=")
      refute Map.has_key?(billing_block, "cache_control")

      assert identity_block["text"] ==
               "You are a Claude agent, built on Anthropic's Claude Agent SDK."

      assert original_system_block["text"] == "You are helpful."
    end

    test "prepare_request combines Claude subscription and manual beta headers" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, "Hello",
                 anthropic_beta: ["top-level-beta"],
                 provider_options: [
                   auth_mode: :oauth,
                   access_token: "oauth-anthropic-token-123",
                   with_claude_subscription: true,
                   anthropic_beta: ["provider-beta", "interleaved-thinking-2025-05-14"]
                 ]
               )

      features = req_beta_features(request)

      assert "top-level-beta" in features
      assert "provider-beta" in features
      assert "oauth-2025-04-20" in features
      assert "interleaved-thinking-2025-05-14" in features
      assert Enum.count(features, &(&1 == "interleaved-thinking-2025-05-14")) == 1
    end

    test "prepare_request applies Claude subscription OAuth shaping end to end" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system("You are helpful."),
          ReqLLM.Context.user("Hello from prepared oauth")
        ])

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, context,
                 with_claude_subscription: true,
                 anthropic_beta: ["top-level-beta"],
                 provider_options: [
                   auth_mode: :oauth,
                   access_token: "oauth-prepared-token"
                 ],
                 max_tokens: 64
               )

      assert request_header(request, "authorization") == "Bearer oauth-prepared-token"
      assert request_header(request, "x-api-key") == nil
      assert request_header(request, "user-agent") == "claude-cli/2.1.322 (external, cli)"
      assert request_header(request, "x-app") == "claude-code"
      assert query_param(request, "beta") == "true"

      features = req_beta_features(request)

      assert "top-level-beta" in features
      assert "oauth-2025-04-20" in features
      assert "interleaved-thinking-2025-05-14" in features

      decoded = decoded_request_body(request)

      assert decoded["model"] == "claude-sonnet-4-5-20250929"
      assert decoded["max_tokens"] == 64

      [billing_block, identity_block, original_system_block] = decoded["system"]

      assert String.starts_with?(
               billing_block["text"],
               "x-anthropic-billing-header: cc_version=2.1.322."
             )

      assert identity_block["text"] ==
               "You are a Claude agent, built on Anthropic's Claude Agent SDK."

      assert original_system_block["text"] == "You are helpful."
    end

    test "streaming prepare_request shapes oauth requests" do
      {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-5-20250929")

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system("You are helpful."),
          ReqLLM.Context.user("Hello from streaming oauth")
        ])

      assert {:ok, %Request{} = request} =
               Anthropic.prepare_request(:chat, model, context,
                 stream: true,
                 anthropic_beta: ["stream-top-level-beta"],
                 provider_options: [
                   auth_mode: :oauth,
                   access_token: "oauth-stream-token",
                   with_claude_subscription: true
                 ]
               )

      decoded = decoded_request_body(request)

      assert request_header(request, "authorization") == "Bearer oauth-stream-token"
      assert request_header(request, "x-api-key") == nil
      assert request_header(request, "user-agent") == "claude-cli/2.1.322 (external, cli)"
      assert request_header(request, "x-app") == "claude-code"
      assert query_param(request, "beta") == "true"
      assert decoded["stream"] == true

      features = req_beta_features(request)

      assert "stream-top-level-beta" in features
      assert "oauth-2025-04-20" in features
      assert "interleaved-thinking-2025-05-14" in features

      assert String.starts_with?(
               List.first(decoded["system"])["text"],
               "x-anthropic-billing-header: cc_version=2.1.322."
             )
    end
  end

  describe "Claude Code version override" do
    setup do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello from oauth")])

      opts = [
        auth_mode: :oauth,
        access_token: "oauth-version-token",
        with_claude_subscription: true
      ]

      {:ok, model: model, context: context, opts: opts}
    end

    test "prepare_request accepts top-level and nested version overrides", %{
      model: model,
      context: context,
      opts: opts
    } do
      for version_opts <- [
            [claude_code_version: "2.1.999"],
            [provider_options: [claude_code_version: "2.1.999"]]
          ] do
        {:ok, request} = Anthropic.prepare_request(:chat, model, context, opts ++ version_opts)

        assert request_header(request, "user-agent") == "claude-cli/2.1.999 (external, cli)"
        assert_custom_billing_header(decoded_request_body(request))
      end
    end

    test "streaming prepare_request uses the override for headers and billing", %{
      model: model,
      context: context,
      opts: opts
    } do
      for version_opts <- [
            [claude_code_version: "2.1.999"],
            [provider_options: [claude_code_version: "2.1.999"]]
          ] do
        {:ok, request} =
          Anthropic.prepare_request(:chat, model, context, opts ++ version_opts ++ [stream: true])

        assert request_header(request, "user-agent") == "claude-cli/2.1.999 (external, cli)"
        assert_custom_billing_header(decoded_request_body(request))
      end
    end

    test "version override does not enable subscription compatibility", %{
      model: model,
      context: context
    } do
      for auth_opts <- [
            [api_key: "test-key", with_claude_subscription: true],
            [auth_mode: :oauth, access_token: "oauth-version-token"]
          ] do
        opts = auth_opts ++ [provider_options: [claude_code_version: "2.1.999"]]
        {:ok, request} = Anthropic.prepare_request(:chat, model, context, opts)

        assert request_header(request, "user-agent") == nil
        assert request_header(request, "x-app") == nil
        body = decoded_request_body(request)
        refute Map.has_key?(body, "system")
        refute Map.has_key?(body, "claude_code_version")

        {:ok, stream_request} =
          Anthropic.prepare_request(:chat, model, context, Keyword.put(opts, :stream, true))

        assert request_header(stream_request, "user-agent") == nil
        assert request_header(stream_request, "x-app") == nil
        stream_body = decoded_request_body(stream_request)
        refute Map.has_key?(stream_body, "system")
        refute Map.has_key?(stream_body, "claude_code_version")
      end
    end

    test "rejects non-string versions", %{model: model, context: context, opts: opts} do
      opts = opts ++ [provider_options: [claude_code_version: 123]]

      assert {:error, _} = Anthropic.prepare_request(:chat, model, context, opts)

      assert {:error, _} =
               Anthropic.prepare_request(:chat, model, context, Keyword.put(opts, :stream, true))
    end
  end

  defp assert_custom_billing_header(body) do
    assert List.first(body["system"])["text"] ==
             "x-anthropic-billing-header: cc_version=2.1.999.8c7; cc_entrypoint=sdk-cli; cch=50206;"

    refute Map.has_key?(body, "claude_code_version")
  end

  defp query_param(%Request{} = request, key) do
    case Request.build_uri(request).query do
      nil -> nil
      query -> URI.decode_query(query)[key]
    end
  end

  defp req_beta_features(%Request{} = request) do
    request
    |> request_header("anthropic-beta")
    |> beta_features()
  end

  defp beta_features(header) when is_binary(header), do: String.split(header, ",")

  test "explicit bearer authentication uses one header and rejects unknown schemes" do
    model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

    credential =
      Anthropic.Headers.resolve_credential(model, api_key: "test", auth_scheme: :bearer)

    headers = Anthropic.Headers.build_request_headers([], credential)
    assert {"authorization", "Bearer test"} in headers
    refute List.keymember?(headers, "x-api-key", 0)

    assert_raise ReqLLM.Error.Invalid.Parameter, ~r/auth_scheme/, fn ->
      Anthropic.Headers.resolve_credential(model, api_key: "test", auth_scheme: :unknown)
    end
  end

  test "file references enable the files beta once with either header builder" do
    credential = %{kind: :api_key, token: "test"}
    beta = "files-api-2025-04-14"

    assert [] =
             Anthropic.Headers.build_beta_headers([thinking: %{"type" => "adaptive"}], credential)

    for part <- [%{"source" => %{"file_id" => "f1"}}, %{file_id: "f2"}] do
      message = %{ReqLLM.Context.user("file") | content: [part]}
      opts = [context: ReqLLM.Context.new([message])]
      assert [{"anthropic-beta", ^beta}] = Anthropic.Headers.build_beta_headers(opts, credential)

      request =
        Anthropic.Headers.put_beta_header(
          Request.new(),
          [anthropic_beta: beta] ++ opts,
          credential
        )

      assert Request.get_header(request, "anthropic-beta") == beta
    end
  end
end

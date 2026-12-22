defmodule ReqLLM.Providers.Anthropic.SubscriptionTest do
  @moduledoc """
  Tests Claude subscription system-prompt shaping and Anthropic credential
  header selection.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Anthropic, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Anthropic

  @identity "You are a Claude agent, built on Anthropic's Claude Agent SDK."
  @subscription [
    auth_mode: :oauth,
    access_token: "oauth-test-token",
    with_claude_subscription: true
  ]

  describe "subscription system prompt" do
    test "omits the billing header when the first user turn has no text" do
      context =
        ReqLLM.Context.new([
          ReqLLM.Context.system("Describe images."),
          ReqLLM.Context.user([ContentPart.image(<<137, 80, 78, 71>>, "image/png")])
        ])

      assert system_texts(encoded_subscription_body(context)) == [@identity, "Describe images."]
    end

    test "does not repeat an identity block the caller already sent" do
      context = ReqLLM.Context.new([ReqLLM.Context.system(@identity), ReqLLM.Context.user("Hi")])

      assert [billing, @identity] = system_texts(encoded_subscription_body(context))
      assert billing =~ "x-anthropic-billing-header: cc_version=2.1.322."
    end

    test "does not add a second billing header" do
      existing = "x-anthropic-billing-header: cc_version=9.9.9.abc; cc_entrypoint=sdk-cli; cch=0;"
      context = ReqLLM.Context.new([ReqLLM.Context.system(existing), ReqLLM.Context.user("Hi")])

      assert system_texts(encoded_subscription_body(context)) == [@identity, existing]
    end

    test "keeps cache_control on a cached system prompt block" do
      context =
        ReqLLM.Context.new([ReqLLM.Context.system("Be brief."), ReqLLM.Context.user("Hello")])

      body = encoded_subscription_body(context, anthropic_prompt_cache: true)

      assert [billing, identity, original] = body["system"]
      assert billing["text"] =~ "x-anthropic-billing-header:"
      assert identity == %{"type" => "text", "text" => @identity}

      assert original == %{
               "type" => "text",
               "text" => "Be brief.",
               "cache_control" => %{"type" => "ephemeral"}
             }
    end

    test "reports the configured Claude Code version in headers and billing" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello there")])
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      {:ok, request} =
        Anthropic.prepare_request(:chat, model, context,
          provider_options: @subscription ++ [claude_code_version: "3.0.1"]
        )

      assert request.headers["user-agent"] == ["claude-cli/3.0.1 (external, cli)"]
      [billing, @identity] = request |> encoded_body() |> system_texts()
      assert billing =~ "cc_version=3.0.1."
    end
  end

  describe "request query parameters" do
    test "adds beta=true to existing keyword params" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      request =
        Req.new(params: [trace: "abc"])
        |> Anthropic.attach(model, provider_options: @subscription)

      assert Enum.sort(request.options[:params]) == [beta: "true", trace: "abc"]
    end

    test "adds beta=true to existing map params" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      request =
        Req.new(params: %{"trace" => "abc"})
        |> Anthropic.attach(model, provider_options: @subscription)

      assert request.options[:params] == %{"trace" => "abc", :beta => "true"}
    end

    test "leaves params alone without a subscription" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      request =
        Req.new(params: [trace: "abc"])
        |> Anthropic.attach(model, provider_options: [auth_mode: :oauth, access_token: "t"])

      assert request.options[:params] == [trace: "abc"]
    end
  end

  describe "auth_scheme" do
    test ":bearer sends the API key as a bearer token" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      for opts <- [
            [api_key: "gateway-key", auth_scheme: :bearer],
            [api_key: "gateway-key", provider_options: [auth_scheme: :bearer]]
          ] do
        request = Anthropic.attach(Req.new(), model, opts)

        assert request.headers["authorization"] == ["Bearer gateway-key"]
        refute Map.has_key?(request.headers, "x-api-key")
      end
    end

    test "rejects an unknown scheme" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          Anthropic.attach(Req.new(), model, api_key: "k", auth_scheme: :basic)
        end

      assert Exception.message(error) =~ "auth_scheme must be :x_api_key or :bearer"
    end
  end

  describe "thinking beta header" do
    test "adaptive thinking with string keys does not request interleaved thinking" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      request =
        Anthropic.attach(Req.new(), model,
          api_key: "k",
          provider_options: [thinking: %{"type" => "adaptive"}]
        )

      refute Map.has_key?(request.headers, "anthropic-beta")
    end

    test "enabled thinking requests interleaved thinking" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      request =
        Anthropic.attach(Req.new(), model,
          api_key: "k",
          provider_options: [thinking: %{"type" => "enabled", "budget_tokens" => 1_024}]
        )

      assert request.headers["anthropic-beta"] == ["interleaved-thinking-2025-05-14"]
    end
  end

  defp encoded_subscription_body(context, opts \\ []) do
    model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

    {:ok, request} =
      Anthropic.prepare_request(:chat, model, context, [provider_options: @subscription] ++ opts)

    encoded_body(request)
  end

  defp encoded_body(request) do
    request |> Anthropic.encode_body() |> ReqLLM.Test.Helpers.json_body()
  end

  defp system_texts(%{"system" => system}) when is_binary(system), do: [system]
  defp system_texts(%{"system" => system}), do: Enum.map(system, & &1["text"])
end

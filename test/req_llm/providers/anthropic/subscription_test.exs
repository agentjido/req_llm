defmodule ReqLLM.Providers.Anthropic.SubscriptionTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Anthropic.Subscription

  @credential %{kind: :oauth_access_token}
  @opts [with_claude_subscription: true, claude_code_version: "1.2.3"]

  test "beta parameters replace existing values only for subscription requests" do
    url = "https://example.invalid/chat?x=1&beta=false"
    assert Subscription.add_subscription_beta_query(url, {@credential, []}) == url
    updated = Subscription.add_subscription_beta_query(url, {@credential, @opts})
    assert URI.decode_query(URI.parse(updated).query) == %{"x" => "1", "beta" => "true"}

    for params <- [nil, %{beta: false}, [{"beta", "false"}, {:beta, false}]] do
      request = %{Request.new() | params: params}
      result = Subscription.put_subscription_beta_param(request, @credential, @opts)
      assert Enum.to_list(result.params) == [beta: "true"]
    end
  end

  test "repeated shaping adds a single identity and billing block only when user text is present" do
    body = %{
      system: ["existing", %{"text" => "another"}],
      messages: [%{"role" => "user", "content" => [%{"type" => "text", "text" => "Hi"}]}]
    }

    assert Subscription.shape_subscription_body(body, Request.new()) == body
    request = Request.new(private: %{req_llm_claude_subscription?: true, options: @opts})
    shaped = Subscription.shape_subscription_body(body, request)
    assert [billing, identity, %{text: "existing"}, %{text: "another"}] = shaped.system
    assert billing.text =~ "cc_version=1.2.3"
    assert Subscription.shape_subscription_body(shaped, request) == shaped

    for messages <- [[], [%{role: "user", content: []}], :invalid] do
      req = Request.new(private: %{req_llm_claude_subscription?: true})

      assert %{system: [^identity]} =
               Subscription.shape_subscription_body(%{messages: messages}, req)
    end
  end
end

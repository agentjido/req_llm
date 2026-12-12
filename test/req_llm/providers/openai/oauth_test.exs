defmodule Provider.OpenAI.OAuthTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.OAuthFixture, only: [jwt_with_account_id: 1]

  alias ReqLLM.Providers.OpenAI.OAuth
  alias ReqLLM.Test.HTTPAdapter

  describe "refresh/2" do
    test "returns refreshed credentials and derives account id from the access token" do
      access_token = jwt_with_account_id("acct_123")

      assert {:ok,
              %{
                "type" => "oauth",
                "access" => ^access_token,
                "refresh" => "fresh-refresh-token",
                "expires" => expires,
                "accountId" => "acct_123"
              }} =
               OAuth.refresh(%{"refresh" => "refresh-token-123"},
                 oauth_http_options:
                   HTTPAdapter.response_options(200, %{
                     "access_token" => access_token,
                     "refresh_token" => "fresh-refresh-token",
                     "expires_in" => 3600
                   })
               )

      assert is_integer(expires)
      assert expires > System.system_time(:millisecond)
    end
  end

  describe "account_id_from_token/1" do
    test "returns nil for malformed or non-binary tokens" do
      assert OAuth.account_id_from_token("not-a-jwt") == nil
      assert OAuth.account_id_from_token("a.invalid-payload.sig") == nil
      assert OAuth.account_id_from_token(123) == nil
    end
  end
end

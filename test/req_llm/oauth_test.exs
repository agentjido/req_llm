defmodule ReqLLM.OAuthTest do
  use ExUnit.Case, async: true
  alias ReqLLM.OAuth

  test "the OAuth transport validates overrides before a token request" do
    assert :adapter in OAuth.http_option_keys()

    assert {:ok, [receive_timeout: 100]} =
             OAuth.http_options(%{"http_options" => %{receive_timeout: 100}})

    assert {:ok, []} = OAuth.http_options(http_options: [bad: true], oauth_http_options: [])

    for bad <- [:invalid, [:bad], [plug: :unsupported], [unknown: true]] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               OAuth.http_options(oauth_http_options: bad)

      if bad == [plug: :unsupported], do: assert(Exception.message(error) =~ ":adapter")
    end
  end

  @tag :tmp_dir
  test "local credential files accept legacy expiry units and reject malformed entries", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "auth.json")
    assert {:error, "Unable to read OAuth file" <> _} = OAuth.resolve(:anthropic, oauth_file: dir)

    for expiry <- [4_000_000_000, "4000000000", 4_000_000_000.0, "unknown", false] do
      data = Jason.encode!(%{anthropic: %{access_token: "demo", expires_at: expiry}})
      File.write!(path, data)

      assert {:ok, %{token: "demo", source: :oauth_file}} =
               OAuth.resolve(:anthropic, %{"oauth_file" => path})

      assert File.read!(path) == data
    end

    File.write!(path, ~s({"anthropic":"invalid"}))
    assert {:error, message} = OAuth.resolve(:anthropic, oauth_file: path)
    assert message =~ "must be a JSON object"
  end
end

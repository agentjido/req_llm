defmodule ReqLLM.OAuthTest do
  use ExUnit.Case, async: false

  alias ReqLLM.OAuth

  setup do
    tmp_dir = Path.join(System.tmp_dir!(), "req_llm_oauth_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    ReqLLM.Test.Env.isolate!(["REQ_LLM_OAUTH_FILE", "REQ_LLM_AUTH_FILE"])

    ReqLLM.TestSupport.ApplicationConfig.put_env(oauth_file: nil, auth_file: nil)

    {:ok, tmp_dir: tmp_dir}
  end

  describe "expiry normalization" do
    test "treats integer, float and numeric string expiries below 10^10 as seconds", %{
      tmp_dir: tmp_dir
    } do
      future_seconds = System.os_time(:second) + 600

      for expires <- [future_seconds, future_seconds + 0.4, Integer.to_string(future_seconds)] do
        path = write_credentials(tmp_dir, %{"access" => "live-access", "expires" => expires})

        assert {:ok, %{token: "live-access", source: :oauth_file}} =
                 OAuth.resolve(:openai, oauth_file: path)
      end
    end

    test "detects expiry given in seconds", %{tmp_dir: tmp_dir} do
      past_seconds = System.os_time(:second) - 600
      path = write_credentials(tmp_dir, %{"access" => "old-access", "expires" => past_seconds})

      assert {:error, message} = OAuth.resolve(:openai, oauth_file: path)
      assert message =~ "are expired and do not include a refresh token"
    end

    test "ignores non-positive and non-numeric expiries", %{tmp_dir: tmp_dir} do
      for expires <- [0, -5, "soon", "12abc", true] do
        path = write_credentials(tmp_dir, %{"access" => "access", "expires" => expires})

        assert {:ok, %{token: "access", source: :oauth_file}} =
                 OAuth.resolve(:openai, oauth_file: path)
      end
    end
  end

  describe "credential shapes" do
    test "rejects provider credentials that are not a JSON object", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "oauth.json")
      File.write!(path, Jason.encode!(%{"openai-codex" => "flat-token"}))

      assert {:error, message} = OAuth.resolve(:openai, oauth_file: path)

      assert message ==
               "OAuth credentials for openai-codex in #{path} must be a JSON object"
    end

    test "reads string-keyed option maps and nested provider options", %{tmp_dir: tmp_dir} do
      path = write_credentials(tmp_dir, %{"access_token" => "map-access"})

      assert {:ok, %{token: "map-access", oauth_file: ^path}} =
               OAuth.resolve(:openai, %{"provider_options" => %{"auth_file" => path}})
    end

    test "falls back to oauth.json in the working directory for non-list options", %{
      tmp_dir: tmp_dir
    } do
      path = write_credentials(tmp_dir, %{"access" => "cwd-access"})

      assert {:ok, %{token: "cwd-access", oauth_file: resolved}} =
               File.cd!(tmp_dir, fn -> OAuth.resolve(:openai, nil) end)

      assert Path.basename(resolved) == Path.basename(path)
    end
  end

  describe "refresh" do
    test "persists refreshed credentials without null fields", %{tmp_dir: tmp_dir} do
      path =
        write_credentials(tmp_dir, %{
          "access" => "expired-access",
          "refresh" => "refresh-token",
          "expires" => System.system_time(:millisecond) - 1_000
        })

      Req.Test.stub(ReqLLM.OAuthRefreshPersistenceTest, fn conn ->
        Req.Test.json(conn, %{
          "access_token" => "fresh-access",
          "refresh_token" => "fresh-refresh",
          "expires_in" => 3600
        })
      end)

      assert {:ok, %{token: "fresh-access", source: :oauth_refresh}} =
               OAuth.resolve(:openai,
                 oauth_file: path,
                 oauth_http_options: [plug: {Req.Test, ReqLLM.OAuthRefreshPersistenceTest}]
               )

      persisted = path |> File.read!() |> Jason.decode!()
      assert persisted["openai-codex"]["access"] == "fresh-access"
      assert persisted["openai-codex"]["refresh"] == "fresh-refresh"
      assert persisted["openai-codex"]["expires"] > System.system_time(:millisecond)
      refute Map.has_key?(persisted["openai-codex"], "accountId")
    end
  end

  defp write_credentials(tmp_dir, credentials) do
    path = Path.join(tmp_dir, "oauth.json")
    File.write!(path, Jason.encode!(%{"openai-codex" => credentials}))
    path
  end
end

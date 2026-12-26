defmodule ReqLLM.Providers.GoogleVertex.TokenCacheTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers.GoogleVertex.TokenCache

  setup do
    # Clear cache before each test
    TokenCache.clear_all()
    :ok
  end

  describe "get_or_refresh/1" do
    test "caches ADC tokens by default source" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      token_fetcher = fn :adc, _opts ->
        Agent.update(counter, &(&1 + 1))

        {:ok,
         %{
           token: "adc-token",
           expires_at: System.system_time(:second) + 3600
         }}
      end

      assert {:ok, "adc-token"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert {:ok, "adc-token"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert Agent.get(counter, & &1) == 1
    end

    test "refreshes expired ADC tokens" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      token_fetcher = fn :adc, _opts ->
        count = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

        {:ok,
         %{
           token: "adc-token-#{count}",
           expires_at: System.system_time(:second) - 1
         }}
      end

      assert {:ok, "adc-token-1"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert {:ok, "adc-token-2"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert Agent.get(counter, & &1) == 2
    end

    test "scopes ADC cache by GOOGLE_APPLICATION_CREDENTIALS so credential swaps refresh" do
      env_snapshot = System.get_env("GOOGLE_APPLICATION_CREDENTIALS")

      on_exit(fn ->
        case env_snapshot do
          nil -> System.delete_env("GOOGLE_APPLICATION_CREDENTIALS")
          value -> System.put_env("GOOGLE_APPLICATION_CREDENTIALS", value)
        end
      end)

      {:ok, counter} = Agent.start_link(fn -> 0 end)

      token_fetcher = fn :adc, _opts ->
        count = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})

        {:ok,
         %{
           token: "adc-token-#{count}",
           expires_at: System.system_time(:second) + 3600
         }}
      end

      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", "/tmp/adc-credentials-a.json")
      assert {:ok, "adc-token-1"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert {:ok, "adc-token-1"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)

      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", "/tmp/adc-credentials-b.json")
      assert {:ok, "adc-token-2"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)

      assert Agent.get(counter, & &1) == 2
    end

    @tag :integration
    test "returns cached token on subsequent calls within TTL" do
      service_account_path = System.get_env("GOOGLE_SERVICE_ACCOUNT_JSON")
      assert service_account_path, "GOOGLE_SERVICE_ACCOUNT_JSON env var required"
      assert File.exists?(service_account_path), "File not found: #{service_account_path}"

      {:ok, token1} = TokenCache.get_or_refresh(service_account_path)
      {:ok, token2} = TokenCache.get_or_refresh(service_account_path)

      # Same token should be returned from cache
      assert token1 == token2
    end

    test "handles invalid JSON error" do
      # Create a temp file with invalid JSON
      temp_path = Path.join(System.tmp_dir!(), "invalid.json")
      File.write!(temp_path, "not valid json")

      result = TokenCache.get_or_refresh(temp_path)
      assert {:error, _reason} = result

      File.rm!(temp_path)
    end

    test "returns clear error for invalid credentials string" do
      # Not a file, not valid JSON
      result = TokenCache.get_or_refresh("not-a-file-and-not-json")

      assert {:error, reason} = result
      assert reason =~ "Invalid service account credentials"
      assert reason =~ "not a valid file path or JSON string"
    end

    @tag :integration
    test "fetches token from every credential input form" do
      service_account_path = System.get_env("GOOGLE_SERVICE_ACCOUNT_JSON")
      assert service_account_path, "GOOGLE_SERVICE_ACCOUNT_JSON env var required"
      assert File.exists?(service_account_path), "File not found: #{service_account_path}"

      json_content = File.read!(service_account_path)
      {:ok, string_map} = Jason.decode(json_content)
      atom_map = Map.new(string_map, fn {k, v} -> {String.to_atom(k), v} end)

      rows = [
        {"file path", service_account_path},
        {"JSON string", json_content},
        {"map", string_map},
        {"map with atom keys", atom_map}
      ]

      for {label, credentials} <- rows do
        TokenCache.clear_all()

        result = TokenCache.get_or_refresh(credentials)

        assert match?({:ok, _}, result), "#{label}: expected {:ok, token}"
        {:ok, token} = result
        assert is_binary(token), "#{label}: token is not a binary"
        assert String.starts_with?(token, "ya29."), "#{label}: token lacks ya29. prefix"
      end
    end
  end

  describe "invalidate/1" do
    @tag :integration
    test "next call fetches a token after invalidation or clear_all" do
      service_account_path = System.get_env("GOOGLE_SERVICE_ACCOUNT_JSON")
      assert service_account_path, "GOOGLE_SERVICE_ACCOUNT_JSON env var required"
      assert File.exists?(service_account_path), "File not found: #{service_account_path}"

      json_content = File.read!(service_account_path)
      {:ok, %{"client_email" => client_email}} = Jason.decode(json_content)

      rows = [
        {"file path, invalidate path", service_account_path,
         fn -> TokenCache.invalidate(service_account_path) end},
        {"JSON string, invalidate client_email", json_content,
         fn -> TokenCache.invalidate(client_email) end},
        {"file path, clear_all", service_account_path, &TokenCache.clear_all/0}
      ]

      for {label, credentials, reset} <- rows do
        TokenCache.clear_all()

        first = TokenCache.get_or_refresh(credentials)
        assert match?({:ok, token} when is_binary(token), first), "#{label}: first fetch failed"

        assert reset.() == :ok, "#{label}: reset did not return :ok"

        second = TokenCache.get_or_refresh(credentials)
        assert match?({:ok, token} when is_binary(token), second), "#{label}: second fetch failed"
      end
    end
  end

  describe "clear_all/0" do
    test "removes all cached tokens" do
      # Verify clear_all doesn't crash
      assert :ok = TokenCache.clear_all()
    end
  end

  describe "cache key behavior" do
    test "every credential input form errors on a bad key and accepts invalidate" do
      temp_path =
        Path.join(
          System.tmp_dir!(),
          "token-cache-key-#{System.unique_integer([:positive])}.json"
        )

      File.write!(
        temp_path,
        Jason.encode!(%{"client_email" => "test@example.com", "private_key" => "invalid"})
      )

      on_exit(fn -> File.rm(temp_path) end)

      rows = [
        {"file path", temp_path, temp_path},
        {"JSON string", ~s({"client_email": "cache-test@example.com", "private_key": "invalid"}),
         "cache-test@example.com"},
        {"map", %{"client_email" => "map-test@example.com", "private_key" => "invalid"},
         "map-test@example.com"},
        {"map with atom keys", %{client_email: "atom-test@example.com", private_key: "invalid"},
         "atom-test@example.com"}
      ]

      for {label, credentials, cache_key} <- rows do
        result = TokenCache.get_or_refresh(credentials)
        assert match?({:error, _}, result), "#{label}: expected an error from JWT signing"

        assert TokenCache.invalidate(cache_key) == :ok, "#{label}: invalidate did not return :ok"
      end
    end

    test "inline credentials share a cached token only when the private key matches" do
      email = "shared@example.iam.gserviceaccount.com"
      {:ok, fetches} = Agent.start_link(fn -> 0 end)

      token_fetcher = fn {:service_account, credentials}, _opts ->
        Agent.update(fetches, &(&1 + 1))

        case credentials do
          %{"private_key" => "key-a"} ->
            {:ok, %{token: "token-a", expires_at: System.system_time(:second) + 3600}}

          _other ->
            {:error, :invalid_grant}
        end
      end

      opts = [token_fetcher: token_fetcher]
      holder = %{"client_email" => email, "private_key" => "key-a"}

      assert {:ok, "token-a"} = TokenCache.get_or_refresh(holder, opts)

      assert {:error, :invalid_grant} =
               TokenCache.get_or_refresh(
                 %{"client_email" => email, "private_key" => "key-b"},
                 opts
               )

      assert {:error, reason} = TokenCache.get_or_refresh(%{"client_email" => email}, opts)
      assert reason =~ "missing required client_email or private_key"

      assert {:error, _} = TokenCache.get_or_refresh(~s({"client_email": "#{email}"}), opts)

      assert {:error, _} =
               TokenCache.get_or_refresh(%{client_email: email, private_key: ""}, opts)

      assert {:error, _} =
               TokenCache.get_or_refresh(%{client_email: email, private_key: nil}, opts)

      assert {:ok, "token-a"} = TokenCache.get_or_refresh(holder, opts)
      assert {:ok, "token-a"} = TokenCache.get_or_refresh(Jason.encode!(holder), opts)

      assert {:ok, "token-a"} =
               TokenCache.get_or_refresh(%{client_email: email, private_key: "key-a"}, opts)

      assert Agent.get(fetches, & &1) == 2
    end

    test "inline credentials do not read a token cached for a file path" do
      path =
        Path.join(
          System.tmp_dir!(),
          "token-cache-path-#{System.unique_integer([:positive])}.json"
        )

      File.write!(
        path,
        Jason.encode!(%{"client_email" => "file@example.com", "private_key" => "key"})
      )

      on_exit(fn -> File.rm(path) end)

      cached = fn _source, _opts ->
        {:ok, %{token: "file-token", expires_at: System.system_time(:second) + 3600}}
      end

      denied = fn _source, _opts -> {:error, :invalid_grant} end

      assert {:ok, "file-token"} = TokenCache.get_or_refresh(path, token_fetcher: cached)

      assert {:error, _} =
               TokenCache.get_or_refresh(%{"client_email" => path}, token_fetcher: denied)

      assert {:error, :invalid_grant} =
               TokenCache.get_or_refresh(
                 %{"client_email" => path, "private_key" => "other"},
                 token_fetcher: denied
               )

      assert {:ok, "file-token"} = TokenCache.get_or_refresh(path, token_fetcher: denied)
    end

    test "caches a bare token from a custom fetcher without asking again" do
      {:ok, fetches} = Agent.start_link(fn -> 0 end)

      token_fetcher = fn :adc, _opts ->
        Agent.update(fetches, &(&1 + 1))
        {:ok, "bare-token"}
      end

      assert {:ok, "bare-token"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert {:ok, "bare-token"} = TokenCache.get_or_refresh(:adc, token_fetcher: token_fetcher)
      assert Agent.get(fetches, & &1) == 1
    end

    test "rejects service account credentials without a client_email" do
      denied = fn _source, _opts ->
        flunk("credentials without client_email must not be fetched")
      end

      assert {:error, "Invalid service account credentials: missing client_email"} =
               TokenCache.get_or_refresh(%{"private_key" => "key"}, token_fetcher: denied)
    end
  end
end

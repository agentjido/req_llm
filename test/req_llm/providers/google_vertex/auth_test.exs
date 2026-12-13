defmodule ReqLLM.Providers.GoogleVertex.AuthTest do
  use ExUnit.Case, async: false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.GoogleVertex.{Auth, TokenCache}

  @env_vars [
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_APPLICATION_CREDENTIALS_JSON",
    "CLOUDSDK_CONFIG"
  ]

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)
  end

  describe "fetch_access_token/2 with ADC" do
    @describetag :tmp_dir

    test "uses authorized_user credentials from GOOGLE_APPLICATION_CREDENTIALS", %{tmp_dir: root} do
      path = write_credentials(root, authorized_user_credentials())
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", path)

      now = System.system_time(:second)
      {:ok, token} = Auth.fetch_access_token(:adc, http_client: refresh_token_http_client())

      assert token.token == "adc-access-token"
      assert token.expires_at > System.system_time(:second)
      assert_in_delta token.expires_at, now + 3600 - 300, 5
    end

    test "uses authorized_user credentials from GOOGLE_APPLICATION_CREDENTIALS_JSON" do
      System.put_env(
        "GOOGLE_APPLICATION_CREDENTIALS_JSON",
        Jason.encode!(authorized_user_credentials())
      )

      {:ok, token} = Auth.fetch_access_token(:adc, http_client: refresh_token_http_client())

      assert token.token == "adc-access-token"
    end

    test "uses the well-known gcloud ADC file", %{tmp_dir: root} do
      write_credentials(root, authorized_user_credentials())

      {:ok, token} =
        Auth.fetch_access_token(:adc,
          config_root_dir: root,
          http_client: refresh_token_http_client()
        )

      assert token.token == "adc-access-token"
    end

    test "honors CLOUDSDK_CONFIG when locating the well-known gcloud ADC file", %{tmp_dir: root} do
      write_credentials(root, authorized_user_credentials())
      System.put_env("CLOUDSDK_CONFIG", root)

      {:ok, token} = Auth.fetch_access_token(:adc, http_client: refresh_token_http_client())

      assert token.token == "adc-access-token"
    end

    test "ignores empty credential env vars", %{tmp_dir: root} do
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", "")
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", "")

      write_credentials(root, authorized_user_credentials())

      {:ok, token} =
        Auth.fetch_access_token(:adc,
          config_root_dir: root,
          http_client: refresh_token_http_client()
        )

      assert token.token == "adc-access-token"
    end

    test "falls back to metadata credentials", %{tmp_dir: root} do
      {:ok, token} =
        Auth.fetch_access_token(:adc,
          config_root_dir: root,
          http_client: metadata_http_client()
        )

      assert token.token == "metadata-access-token"
    end

    test "returns a clear error for impersonated service account ADC files", %{tmp_dir: root} do
      path =
        write_credentials(root, %{
          "type" => "impersonated_service_account"
        })

      System.put_env("GOOGLE_APPLICATION_CREDENTIALS", path)

      assert {:error, reason} =
               Auth.fetch_access_token(:adc, http_client: refresh_token_http_client())

      assert reason =~ "impersonated_service_account credentials are not supported"
    end
  end

  @tag :tmp_dir
  test "retries a failed refresh and caches only the successful token", %{tmp_dir: root} do
    path = write_credentials(root, authorized_user_credentials())
    on_exit(fn -> TokenCache.invalidate({:adc, {:path, path}}) end)

    callback = fn result ->
      Auth.gcp_oauth_before_attempt(:adc,
        credentials_path: path,
        token_fetcher: fn :adc, _opts -> result end
      )
    end

    request = Request.new(url: "https://offline.invalid")
    failed = callback.({:error, :refresh_failed})
    success = callback.({:ok, "fresh"})

    assert {:error, %ReqLLM.Error.API.Request{cause: :refresh_failed, reason: reason}} =
             failed.(request)

    assert reason == "Failed to get GCP access token: :refresh_failed"
    assert {:ok, authenticated} = success.(request)
    assert Request.get_header(authenticated, "authorization") == "Bearer fresh"
    assert {:ok, ^authenticated} = failed.(request)
  end

  describe "fetch_access_token/2 with explicit service accounts" do
    test "rejects non-service-account credential maps before JWT signing" do
      assert {:error, reason} =
               Auth.fetch_access_token({:service_account, authorized_user_credentials()})

      assert reason =~ "expected type service_account"
    end

    test "rejects service-account credentials missing private key" do
      credentials = %{"type" => "service_account", "client_email" => "test@example.com"}

      assert {:error, reason} = Auth.fetch_access_token({:service_account, credentials})

      assert reason =~ "missing required client_email or private_key"
    end
  end

  defp authorized_user_credentials do
    %{
      "type" => "authorized_user",
      "client_id" => "client-id",
      "client_secret" => "client-secret",
      "refresh_token" => "refresh-token"
    }
  end

  defp refresh_token_http_client do
    fn opts ->
      assert opts[:method] == :post
      assert opts[:url] == "https://www.googleapis.com/oauth2/v4/token"
      assert {"Content-Type", "application/x-www-form-urlencoded"} in opts[:headers]

      body = URI.decode_query(opts[:body])
      assert body["grant_type"] == "refresh_token"
      assert body["refresh_token"] == "refresh-token"
      assert body["client_id"] == "client-id"
      assert body["client_secret"] == "client-secret"

      {:ok,
       %{
         status: 200,
         headers: [],
         body:
           Jason.encode!(%{
             "access_token" => "adc-access-token",
             "expires_in" => 3600,
             "token_type" => "Bearer"
           })
       }}
    end
  end

  defp metadata_http_client do
    fn opts ->
      assert opts[:method] == :get

      assert opts[:url] ==
               "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"

      assert {"metadata-flavor", "Google"} in opts[:headers]

      {:ok,
       %{
         status: 200,
         headers: [],
         body:
           Jason.encode!(%{
             "access_token" => "metadata-access-token",
             "expires_in" => 3600,
             "token_type" => "Bearer"
           })
       }}
    end
  end

  defp write_credentials(root, credentials) do
    path = Path.join(root, "application_default_credentials.json")
    File.write!(path, Jason.encode!(credentials))
    path
  end

  @tag :tmp_dir
  test "invalid ADC files and JSON fail locally and the cache scope does not expose credentials",
       %{tmp_dir: dir} do
    path = Path.join(dir, "adc.json")

    assert {:error, "Failed to read ADC" <> _} =
             Auth.fetch_access_token(:adc, credentials_path: path)

    File.write!(path, "{")

    assert {:error, "Failed to parse ADC" <> _} =
             Auth.fetch_access_token(:adc, credentials_path: path)

    System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", "[")
    assert {:error, "Failed to parse GOOGLE" <> _} = Auth.fetch_access_token(:adc)
    scope = Auth.adc_cache_scope()
    assert {:json, n} = scope
    assert is_integer(n)
    System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", ~s({"type":"other"}))
    refute Auth.adc_cache_scope() == scope
    assert {:error, "Unsupported ADC" <> _} = Auth.fetch_access_token(:adc)
    assert {:error, "Failed to read service account" <> _} = Auth.get_access_token(dir)
  end

  test "service account assertions use the token endpoint as audience and honor token expiry" do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    account = %{client_email: "demo@offline.invalid", private_key: pem, type: "service_account"}
    System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", Jason.encode!(account))

    adapter = fn request ->
      assert request.method == :post
      data = URI.decode_query(request.body)
      [_, payload, signature] = String.split(data["assertion"], ".")
      claims = payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
      assert claims["iss"] == account.client_email
      assert claims["aud"] == request.url
      assert claims["exp"] - claims["iat"] == 3600
      assert byte_size(signature) > 0

      {:ok,
       ReqLLM.HTTP.Response.new(status: 200, body: ~s({"access_token":"mock","expires_in":600}))}
    end

    now = System.system_time(:second)

    assert {:ok, %{token: "mock", expires_at: expires}} =
             Auth.fetch_access_token(:adc, http_options: [adapter: adapter])

    assert_in_delta expires, now + 300, 5

    for {status, reason} <- [{200, "response decode failed"}, {401, "failed with status 401"}] do
      fail = fn _ -> {:ok, ReqLLM.HTTP.Response.new(status: status, body: "invalid")} end
      assert {:error, message} = Auth.fetch_access_token(account, http_options: [adapter: fail])
      assert message =~ reason
    end
  end

  test "the token hook defers lookup and the HTTP bridge passes through raw bodies" do
    hook = Auth.gcp_oauth_before_attempt(fn -> {:ok, "fresh"} end)
    assert {:ok, req} = hook.(Request.new())
    assert Request.get_header(req, "authorization") == "Bearer fresh"
    assert {:error, %{cause: :missing_credentials}} = Auth.gcp_oauth_before_attempt(nil).(req)

    adapter = fn request ->
      assert request.body == ""

      {:ok,
       ReqLLM.HTTP.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: "{}"
       )}
    end

    assert {:ok, %{body: "{}"}} =
             Auth.request_with_finch(
               method: :get,
               url: "https://offline.invalid",
               headers: [],
               adapter: adapter
             )
  end
end

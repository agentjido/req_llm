defmodule ReqLLM.Providers.GoogleVertex.ServiceAccountTokenTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers.GoogleVertex.Auth

  @env_vars [
    "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_APPLICATION_CREDENTIALS_JSON",
    "CLOUDSDK_CONFIG",
    "HOME"
  ]

  setup_all do
    private_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, private_key)])
    public_key = {:RSAPublicKey, elem(private_key, 2), elem(private_key, 3)}

    %{
      service_account: %{
        "type" => "service_account",
        "client_email" => "svc@project.iam.gserviceaccount.com",
        "private_key" => pem
      },
      public_key: public_key
    }
  end

  setup do
    ReqLLM.Test.Env.isolate!(@env_vars)
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    %{defaults: defaults}
  end

  describe "service account JWT exchange" do
    test "signs an RS256 JWT for the cloud-platform scope and returns the exchanged token",
         %{service_account: service_account, public_key: public_key, defaults: defaults} do
      parent = self()

      stub_token_endpoint(defaults, fn conn, form ->
        send(parent, {:token_request, conn.method, conn.host, conn.request_path, form})
        Req.Test.json(conn, %{"access_token" => "sa-access-token", "expires_in" => 3600})
      end)

      assert {:ok, "sa-access-token"} = Auth.get_access_token(service_account)

      assert_received {:token_request, "POST", "oauth2.googleapis.com", "/token", form}
      assert form["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer"

      [header_b64, claims_b64, signature_b64] = String.split(form["assertion"], ".")
      assert %{"alg" => "RS256", "typ" => "JWT"} = decode_segment(header_b64)

      claims = decode_segment(claims_b64)
      assert claims["iss"] == "svc@project.iam.gserviceaccount.com"
      assert claims["scope"] == "https://www.googleapis.com/auth/cloud-platform"
      assert claims["aud"] == "https://oauth2.googleapis.com/token"
      assert claims["exp"] - claims["iat"] == 3600

      signature = Base.url_decode64!(signature_b64, padding: false)
      assert :public_key.verify("#{header_b64}.#{claims_b64}", :sha256, signature, public_key)
    end

    test "uses the token endpoint's expires_in minus the safety margin",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        Req.Test.json(conn, %{"access_token" => "short-lived", "expires_in" => 1000})
      end)

      now = System.system_time(:second)

      assert {:ok, %{token: "short-lived", expires_at: expires_at}} =
               Auth.fetch_access_token({:service_account, service_account})

      assert expires_at in (now + 700)..(now + 702)
    end

    test "assumes a one hour lifetime when expires_in is missing",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        Req.Test.json(conn, %{"access_token" => "no-expiry"})
      end)

      now = System.system_time(:second)

      assert {:ok, %{token: "no-expiry", expires_at: expires_at}} =
               Auth.fetch_access_token(service_account)

      assert expires_at in (now + 3300)..(now + 3302)
    end

    test "reports the status and body when the token endpoint rejects the JWT",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => "invalid_grant"})
      end)

      assert {:error, reason} = Auth.get_access_token(service_account)
      assert reason =~ "Token exchange failed with status 400"
      assert reason =~ "invalid_grant"
    end

    test "reports transport failures of the token exchange",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert {:error, reason} = Auth.get_access_token(service_account)
      assert reason =~ "Token exchange request failed"
      assert reason =~ "econnrefused"
    end

    test "accepts the credentials as a JSON string",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        Req.Test.json(conn, %{"access_token" => "from-json-string"})
      end)

      assert {:ok, "from-json-string"} = Auth.get_access_token(Jason.encode!(service_account))
    end

    test "returns a signing error for a private key that is not a PEM key" do
      credentials = %{"client_email" => "svc@example.com", "private_key" => "not a pem"}

      assert {:error, reason} = Auth.get_access_token(credentials)
      assert reason =~ "Failed to sign JWT"
    end
  end

  describe "service account credential sources" do
    test "rejects a string that is neither a file nor JSON without echoing it" do
      assert {:error, reason} = Auth.get_access_token("{not json secret")

      assert reason ==
               "Invalid service account credentials: not a valid file path or JSON string (16 chars)"
    end

    test "reports an unreadable credentials path" do
      dir = tmp_dir("unreadable")

      assert {:error, reason} = Auth.get_access_token(dir)
      assert reason =~ "Failed to read service account file"
      assert reason =~ "eisdir"
    end
  end

  describe "application default credentials" do
    test "uses a service_account ADC file passed as credentials_path",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        Req.Test.json(conn, %{"access_token" => "adc-service-account"})
      end)

      path = write_json("adc-sa", service_account)

      assert {:ok, %{token: "adc-service-account"}} =
               Auth.fetch_access_token(:adc, credentials_path: path)
    end

    test "treats untyped credentials with a private key as a service account",
         %{service_account: service_account, defaults: defaults} do
      stub_token_endpoint(defaults, fn conn, _form ->
        Req.Test.json(conn, %{"access_token" => "untyped-service-account"})
      end)

      System.put_env(
        "GOOGLE_APPLICATION_CREDENTIALS_JSON",
        Jason.encode!(Map.delete(service_account, "type"))
      )

      assert {:ok, %{token: "untyped-service-account"}} = Auth.fetch_access_token(:adc)
    end

    test "treats untyped credentials with a refresh token as an authorized user" do
      credentials = %{
        "client_id" => "client-id",
        "client_secret" => "client-secret",
        "refresh_token" => "refresh-token"
      }

      path = write_json("adc-untyped-user", credentials)

      http_client = fn opts ->
        assert URI.decode_query(opts[:body])["grant_type"] == "refresh_token"
        {:ok, %{status: 200, headers: [], body: token_body("untyped-user-token")}}
      end

      assert {:ok, %{token: "untyped-user-token"}} =
               Auth.fetch_access_token(:adc,
                 credentials_path: path,
                 http_client: {http_client, []}
               )
    end

    test "rejects credentials of an unknown type" do
      path = write_json("adc-unknown", %{"type" => "mystery_account"})

      assert {:error, reason} = Auth.fetch_access_token(:adc, credentials_path: path)
      assert reason == ~s(Unsupported ADC credential type: "mystery_account")
    end

    test "reports a malformed ADC file" do
      path = Path.join(tmp_dir("adc-malformed"), "credentials.json")
      File.write!(path, "{malformed")

      assert {:error, reason} = Auth.fetch_access_token(:adc, credentials_path: path)
      assert reason =~ "Failed to parse ADC credentials file #{path}"
    end

    test "reports a missing ADC file" do
      path = Path.join(tmp_dir("adc-missing"), "missing.json")

      assert {:error, reason} = Auth.fetch_access_token(:adc, credentials_path: path)
      assert reason == "Failed to read ADC credentials file #{path}: :enoent"
    end

    test "reports malformed GOOGLE_APPLICATION_CREDENTIALS_JSON" do
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", "{malformed")

      assert {:error, reason} = Auth.fetch_access_token(:adc)
      assert reason =~ "Failed to parse GOOGLE_APPLICATION_CREDENTIALS_JSON"
    end

    test "finds the well-known gcloud file under HOME" do
      home = tmp_dir("home")
      gcloud = Path.join(home, ".config/gcloud")
      File.mkdir_p!(gcloud)

      File.write!(
        Path.join(gcloud, "application_default_credentials.json"),
        Jason.encode!(%{"type" => "impersonated_service_account"})
      )

      System.put_env("HOME", home)

      assert {:error, reason} = Auth.fetch_access_token(:adc)
      assert reason =~ "impersonated_service_account credentials are not supported"
    end

    test "turns token endpoint failures from Goth into ADC errors" do
      path =
        write_json("adc-rejected", %{
          "type" => "authorized_user",
          "client_id" => "client-id",
          "client_secret" => "client-secret",
          "refresh_token" => "revoked"
        })

      http_client = fn _opts ->
        {:ok, %{status: 401, headers: [], body: ~s({"error":"invalid_grant"})}}
      end

      assert {:error, reason} =
               Auth.fetch_access_token(:adc, credentials_path: path, http_client: http_client)

      assert reason =~ "Failed to get ADC access token: unexpected status 401 from Google"
      assert reason =~ ~s({"error":"invalid_grant"})
    end

    test "turns a raising HTTP client into an ADC error" do
      http_client = fn _opts -> raise "metadata server unreachable" end

      assert {:error, reason} = Auth.fetch_access_token(:metadata, http_client: http_client)
      assert reason == "Failed to get ADC access token: metadata server unreachable"
    end
  end

  describe "adc_cache_scope/1" do
    test "keys inline JSON credentials by content so a credential swap changes the scope" do
      System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", ~s({"type":"authorized_user"}))
      first = Auth.adc_cache_scope()

      System.put_env("GOOGLE_APPLICATION_CREDENTIALS_JSON", ~s({"type":"service_account"}))
      second = Auth.adc_cache_scope()

      assert {:json, hash} = first
      assert is_integer(hash)
      assert {:json, _} = second
      refute first == second
    end

    test "uses the credentials path when one is configured" do
      assert Auth.adc_cache_scope(credentials_path: "/etc/creds.json") ==
               {:path, "/etc/creds.json"}
    end
  end

  defp stub_token_endpoint(defaults, responder) do
    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      responder.(conn, URI.decode_query(body))
    end

    Req.default_options(Keyword.merge(defaults, plug: plug, retry: false))
  end

  defp decode_segment(segment) do
    segment |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end

  defp token_body(token) do
    Jason.encode!(%{"access_token" => token, "expires_in" => 3600, "token_type" => "Bearer"})
  end

  defp tmp_dir(name) do
    dir = Path.join(System.tmp_dir!(), "req_llm_#{name}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp write_json(name, data) do
    path = Path.join(tmp_dir(name), "credentials.json")
    File.write!(path, Jason.encode!(data))
    path
  end
end

defmodule ReqLLM.Providers.AmazonBedrock.SigV4RetryTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock.Auth
  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter

  @empty_body_sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

  describe "AWSAuthAdapter SigV4 helpers" do
    test "ensure_sigv4_available!/0 succeeds using AWSAuth without AWSAuth.Req" do
      assert :ok == AWSAuthAdapter.ensure_sigv4_available!()
    end

    test "sign_authorization_header/5 delegates directly to AWSAuth" do
      creds = test_credentials()
      timestamp = ~N[2026-04-01 12:00:00]
      url = "https://bedrock-runtime.us-east-1.amazonaws.com/model/test-model/invoke"
      body = Jason.encode!(%{"prompt" => "hello"})

      signed =
        AWSAuthAdapter.sign_authorization_header(
          creds,
          "POST",
          url,
          "bedrock",
          headers: [{"content-type", "application/json"}],
          payload: body,
          timestamp: timestamp
        )

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          url,
          "bedrock",
          headers: [{"content-type", "application/json"}],
          payload: body,
          timestamp: timestamp
        )

      assert Map.new(signed) == Map.new(expected)
    end
  end

  describe "sign_http_request/3" do
    test "signs a Bedrock POST request with JSON binary body" do
      creds = test_credentials()
      timestamp = ~N[2026-04-01 12:00:00]
      body = Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "hi"}]})

      request = %Request{
        method: :post,
        base_url: "https://bedrock-runtime.us-east-1.amazonaws.com",
        url: "/model/anthropic.claude-3-5-sonnet-20241022-v2:0/converse",
        headers: [{"Content-Type", "application/json"}],
        body: body
      }

      signed = Auth.sign_http_request(request, creds, service: "bedrock", timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected_url =
        "https://bedrock-runtime.us-east-1.amazonaws.com" <>
          "/model/anthropic.claude-3-5-sonnet-20241022-v2:0/converse"

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          expected_url,
          "bedrock",
          headers: [{"content-type", "application/json"}],
          payload: body,
          timestamp: timestamp
        )
        |> Map.new()

      assert signed.body == body
      assert headers["authorization"] == expected["authorization"]
      assert headers["host"] == "bedrock-runtime.us-east-1.amazonaws.com"
      assert headers["x-amz-date"] == "20260401T120000Z"
      assert headers["x-amz-content-sha256"] == sha256_hex(body)
      assert headers["content-type"] == "application/json"
      refute Map.has_key?(headers, "x-amz-security-token")
      refute Map.has_key?(signed.private, :aws_sigv4_origin)
      refute Map.has_key?(signed.private, :aws_sigv4_generated)
    end

    test "flattens iodata body to binary before hashing and signing" do
      creds = test_credentials()
      timestamp = ~N[2026-04-01 12:05:00]
      iodata_body = ["{\"input\":", ["\"hello", ?\s, "world\""], "}"]
      binary_body = IO.iodata_to_binary(iodata_body)

      request = %Request{
        method: :post,
        url: "https://bedrock-runtime.us-east-1.amazonaws.com/model/amazon.nova-pro-v1:0/invoke",
        headers: [{"content-type", "application/json"}],
        body: iodata_body
      }

      signed = Auth.sign_http_request(request, creds, endpoint: :runtime, timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          request.url,
          "bedrock",
          headers: [{"content-type", "application/json"}],
          payload: binary_body,
          timestamp: timestamp
        )
        |> Map.new()

      assert signed.body == binary_body
      assert headers["x-amz-content-sha256"] == sha256_hex(binary_body)
      assert headers["authorization"] == expected["authorization"]
    end

    test "signs a Bedrock GET request with nil body and merged query params" do
      creds = test_credentials(region: "us-west-2")
      timestamp = ~N[2026-04-01 12:10:00]

      request = %Request{
        method: :get,
        base_url: "https://bedrock.us-west-2.amazonaws.com",
        url: "/model-invocation-jobs?sortBy=CreationTime",
        params: [maxResults: 10, statusEquals: "InProgress"],
        headers: [{"accept", "application/json"}],
        body: nil
      }

      signed = Auth.sign_http_request(request, creds, service: "bedrock", timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected_url =
        "https://bedrock.us-west-2.amazonaws.com/model-invocation-jobs" <>
          "?sortBy=CreationTime&maxResults=10&statusEquals=InProgress"

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "GET",
          expected_url,
          "bedrock",
          headers: [{"accept", "application/json"}],
          payload: "",
          timestamp: timestamp
        )
        |> Map.new()

      assert signed.body == nil
      assert headers["host"] == "bedrock.us-west-2.amazonaws.com"
      assert headers["x-amz-content-sha256"] == @empty_body_sha256
      assert headers["authorization"] == expected["authorization"]
      assert headers["authorization"] =~ "/us-west-2/bedrock/aws4_request"
    end

    test "preserves duplicate query params when signing GET requests" do
      creds = test_credentials()
      timestamp = ~N[2026-04-01 12:12:00]

      request = %Request{
        method: :get,
        base_url: "https://bedrock.us-east-1.amazonaws.com",
        url: "/model-invocation-jobs",
        params: [{"tag", "alpha"}, {"tag", "beta"}],
        headers: [],
        body: nil
      }

      signed = Auth.sign_http_request(request, creds, service: "bedrock", timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "GET",
          "https://bedrock.us-east-1.amazonaws.com/model-invocation-jobs?tag=alpha&tag=beta",
          "bedrock",
          headers: [],
          payload: "",
          timestamp: timestamp
        )
        |> Map.new()

      assert headers["authorization"] == expected["authorization"]
    end

    test "signs an STS AssumeRole POST request with sts service" do
      creds = test_credentials(region: "us-east-1")
      timestamp = ~N[2026-04-01 12:15:00]

      body =
        URI.encode_query([
          {"Action", "AssumeRole"},
          {"Version", "2011-06-15"},
          {"RoleArn", "arn:aws:iam::123456789012:role/BedrockRole"},
          {"RoleSessionName", "req-llm-session"}
        ])

      request = %Request{
        method: :post,
        url: "https://sts.us-east-1.amazonaws.com/",
        headers: [{"Content-Type", "application/x-www-form-urlencoded"}],
        body: body
      }

      signed = Auth.sign_http_request(request, creds, service: "sts", timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          "https://sts.us-east-1.amazonaws.com/",
          "sts",
          headers: [{"content-type", "application/x-www-form-urlencoded"}],
          payload: body,
          timestamp: timestamp
        )
        |> Map.new()

      assert headers["host"] == "sts.us-east-1.amazonaws.com"
      assert headers["authorization"] == expected["authorization"]
      assert headers["authorization"] =~ "/us-east-1/sts/aws4_request"
      assert headers["x-amz-content-sha256"] == sha256_hex(body)
    end

    test "signs a Bedrock Mantle request preserving base_url path prefix" do
      creds = test_credentials(region: "us-east-1")
      timestamp = ~N[2026-04-01 12:20:00]
      body = Jason.encode!(%{"model" => "openai.gpt-oss-120b", "messages" => []})

      request = %Request{
        method: :post,
        base_url: "https://bedrock-mantle.us-east-1.api.aws/v1",
        url: "/chat/completions",
        headers: [{"content-type", "application/json"}],
        body: body
      }

      signed = Auth.sign_http_request(request, creds, endpoint: :mantle, timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          "https://bedrock-mantle.us-east-1.api.aws/v1/chat/completions",
          "bedrock-mantle",
          headers: [{"content-type", "application/json"}],
          payload: body,
          timestamp: timestamp
        )
        |> Map.new()

      assert headers["host"] == "bedrock-mantle.us-east-1.api.aws"
      assert headers["authorization"] == expected["authorization"]
      assert headers["authorization"] =~ "/us-east-1/bedrock-mantle/aws4_request"
    end

    test "signs requests with temporary credentials including session_token" do
      session_token = "FwoGZXIvYXdzEBYaDHhBTEMPLESessionToken123"
      creds = test_credentials(session_token: session_token)
      timestamp = ~N[2026-04-01 12:25:00]
      body = Jason.encode!(%{"messages" => []})

      request = %Request{
        method: :post,
        url: "https://bedrock-runtime.us-east-1.amazonaws.com/model/test-model/invoke",
        headers: [{"content-type", "application/json"}],
        body: body
      }

      signed = Auth.sign_http_request(request, creds, service: "bedrock", timestamp: timestamp)
      headers = Map.new(signed.headers)

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          request.url,
          "bedrock",
          headers: [{"content-type", "application/json"}],
          payload: body,
          timestamp: timestamp
        )
        |> Map.new()

      assert headers["x-amz-security-token"] == session_token
      assert headers["authorization"] == expected["authorization"]
      assert headers["authorization"] =~ "x-amz-security-token"

      plain_map_creds = %{
        access_key_id: creds.access_key_id,
        secret_access_key: creds.secret_access_key,
        session_token: session_token,
        region: creds.region
      }

      signed_from_map =
        Auth.sign_http_request(request, plain_map_creds, service: "bedrock", timestamp: timestamp)

      assert Map.new(signed_from_map.headers) == headers
    end

    test "handles Bearer API key credentials without duplicating auth headers on retry" do
      request = %Request{
        method: :post,
        url: "https://bedrock-runtime.us-east-1.amazonaws.com/model/test-model/invoke",
        headers: [{"Authorization", "Bearer stale-token"}, {"Content-Type", "application/json"}],
        body: "{}"
      }

      signed =
        Auth.sign_http_request(
          request,
          %{api_key: "fresh-api-key", region: "us-east-1"},
          endpoint: :runtime,
          model_family: "anthropic"
        )

      assert header_count(signed.headers, "authorization") == 1
      assert Map.new(signed.headers)["authorization"] == "Bearer fresh-api-key"

      mantle_signed =
        Auth.sign_http_request(
          %Request{
            method: :post,
            url: "https://bedrock-mantle.us-east-1.api.aws/v1/messages",
            headers: [{"X-Api-Key", "old-key"}],
            body: "{}"
          },
          %{api_key: "mantle-key", region: "us-east-1"},
          endpoint: :mantle,
          model_family: "anthropic"
        )

      assert header_count(mantle_signed.headers, "x-api-key") == 1
      assert Map.new(mantle_signed.headers)["x-api-key"] == "mantle-key"
    end
  end

  describe "sigv4_before_attempt/2 retry re-signing" do
    test "strips prior signing headers and re-signs cleanly across retries with fresh dates" do
      session_token = "FwoGZXIvYXdzRetrySessionToken999"
      creds = test_credentials(session_token: session_token)
      t1 = ~N[2026-04-01 10:00:00]
      t2 = ~N[2026-04-01 10:00:05]
      t3 = ~N[2026-04-01 10:00:12]
      clock = sequence_clock([t1, t2, t3])
      body = Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "retry test"}]})

      base_request = %Request{
        method: :post,
        base_url: "https://bedrock-runtime.us-east-1.amazonaws.com",
        url: "/model/anthropic.claude-3-5-sonnet-20241022-v2:0/converse",
        headers: [
          {"Content-Type", "application/json"},
          {"X-Amzn-Bedrock-Trace", "ENABLED"}
        ],
        body: body
      }

      before_attempt = Auth.sigv4_before_attempt(creds, service: "bedrock", clock: clock)
      expected_url = Request.build_url(base_request)
      prepared_request = Request.append_before_attempt(base_request, before_attempt)

      {:ok, attempt_1} = Request.run_before_attempt(prepared_request)
      {:ok, attempt_2} = Request.run_before_attempt(attempt_1)
      {:ok, attempt_3} = Request.run_before_attempt(attempt_2)

      expected_attempts = [
        {attempt_1, t1, "20260401T100000Z"},
        {attempt_2, t2, "20260401T100005Z"},
        {attempt_3, t3, "20260401T100012Z"}
      ]

      for {attempt, timestamp, expected_date} <- expected_attempts do
        assert header_count(attempt.headers, "authorization") == 1
        assert header_count(attempt.headers, "x-amz-date") == 1
        assert header_count(attempt.headers, "x-amz-content-sha256") == 1
        assert header_count(attempt.headers, "x-amz-security-token") == 1
        assert header_count(attempt.headers, "host") == 1
        assert header_count(attempt.headers, "content-type") == 1
        assert header_count(attempt.headers, "x-amzn-bedrock-trace") == 1

        headers_map = Map.new(attempt.headers)
        assert headers_map["x-amz-date"] == expected_date
        assert headers_map["x-amz-security-token"] == session_token
        assert headers_map["x-amz-content-sha256"] == sha256_hex(body)
        assert headers_map["host"] == "bedrock-runtime.us-east-1.amazonaws.com"
        assert headers_map["content-type"] == "application/json"
        assert headers_map["x-amzn-bedrock-trace"] == "ENABLED"

        expected =
          AWSAuth.sign_authorization_header(
            creds,
            "POST",
            expected_url,
            "bedrock",
            headers: [
              {"content-type", "application/json"},
              {"x-amzn-bedrock-trace", "ENABLED"}
            ],
            payload: body,
            timestamp: timestamp
          )
          |> Map.new()

        assert headers_map["authorization"] == expected["authorization"]
        refute signed_headers_list(headers_map["authorization"]) =~ "authorization"
      end

      auth_values =
        Enum.map([attempt_1, attempt_2, attempt_3], fn req ->
          Map.new(req.headers)["authorization"]
        end)

      assert length(Enum.uniq(auth_values)) == 3
    end

    test "strips mixed-case and duplicate stale headers using real UTC clock" do
      creds = test_credentials()
      body = Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "stale"}]})
      url = "https://bedrock-runtime.us-east-1.amazonaws.com/model/test-model/invoke"

      stale_request = %Request{
        method: :post,
        url: url,
        headers: [
          {"Authorization", "AWS4-HMAC-SHA256 stale-1"},
          {"authorization", "AWS4-HMAC-SHA256 stale-2"},
          {"X-Amz-Date", "20200101T000000Z"},
          {"x-amz-date", "20200101T000001Z"},
          {"X-Amz-Content-Sha256", "0000000000000000"},
          {"X-Amz-Security-Token", "stale-token"},
          {"Host", "stale.example.com"},
          {"Content-Type", "application/json"}
        ],
        body: body
      }

      before_attempt = Auth.sigv4_before_attempt(creds, service: "bedrock")
      signed = before_attempt.(stale_request)
      headers_map = Map.new(signed.headers)

      assert header_count(signed.headers, "authorization") == 1
      assert header_count(signed.headers, "x-amz-date") == 1
      assert header_count(signed.headers, "x-amz-content-sha256") == 1
      assert header_count(signed.headers, "x-amz-security-token") == 0
      assert header_count(signed.headers, "host") == 1
      assert header_count(signed.headers, "content-type") == 1

      assert headers_map["host"] == "bedrock-runtime.us-east-1.amazonaws.com"
      assert headers_map["x-amz-content-sha256"] == sha256_hex(body)
      assert headers_map["x-amz-date"] =~ ~r/\A\d{8}T\d{6}Z\z/
      refute headers_map["x-amz-date"] in ["20200101T000000Z", "20200101T000001Z"]

      signed_timestamp = parse_amz_date!(headers_map["x-amz-date"])

      expected =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          url,
          "bedrock",
          headers: [{"content-type", "application/json"}],
          payload: body,
          timestamp: signed_timestamp
        )
        |> Map.new()

      assert headers_map["authorization"] == expected["authorization"]
    end

    test "re-signs STS requests cleanly across retries" do
      creds = test_credentials(region: "eu-west-1")
      t1 = ~N[2026-04-01 11:00:00]
      t2 = ~N[2026-04-01 11:00:08]
      clock = sequence_clock([t1, t2])
      body = "Action=AssumeRole&Version=2011-06-15&RoleArn=arn%3Aaws%3Aiam%3A%3A123%3Arole%2Fr"
      url = "https://sts.eu-west-1.amazonaws.com/"

      request = %Request{
        method: :post,
        url: url,
        headers: [{"Content-Type", "application/x-www-form-urlencoded"}],
        body: body
      }

      before_attempt = Auth.sigv4_before_attempt(creds, service: "sts", clock: clock)
      attempt_1 = before_attempt.(request)
      attempt_2 = before_attempt.(attempt_1)

      assert header_count(attempt_2.headers, "authorization") == 1
      assert header_count(attempt_2.headers, "x-amz-date") == 1
      assert header_count(attempt_2.headers, "x-amz-content-sha256") == 1
      assert header_count(attempt_2.headers, "host") == 1

      headers_1 = Map.new(attempt_1.headers)
      headers_2 = Map.new(attempt_2.headers)

      assert headers_1["x-amz-date"] == "20260401T110000Z"
      assert headers_2["x-amz-date"] == "20260401T110008Z"
      refute headers_1["authorization"] == headers_2["authorization"]

      expected_2 =
        AWSAuth.sign_authorization_header(
          creds,
          "POST",
          url,
          "sts",
          headers: [{"content-type", "application/x-www-form-urlencoded"}],
          payload: body,
          timestamp: t2
        )
        |> Map.new()

      assert headers_2["authorization"] == expected_2["authorization"]
      assert headers_2["authorization"] =~ "/eu-west-1/sts/aws4_request"
    end
  end

  defp test_credentials(overrides \\ []) do
    fields =
      Keyword.merge(
        [
          access_key_id: "AKIAIOSFODNN7EXAMPLE",
          secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
          region: "us-east-1"
        ],
        overrides
      )

    AWSAuthAdapter.credentials_struct(fields)
  end

  defp sequence_clock(timestamps) do
    {:ok, agent} = Agent.start_link(fn -> timestamps end)

    fn ->
      Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
    end
  end

  defp header_count(headers, name) do
    target = String.downcase(name, :ascii)

    Enum.count(headers, fn {key, _value} ->
      key |> to_string() |> String.downcase(:ascii) == target
    end)
  end

  defp signed_headers_list(auth_header) do
    case Regex.run(~r/SignedHeaders=([^,]+)/, auth_header) do
      [_, signed_headers] -> signed_headers
      nil -> ""
    end
  end

  defp sha256_hex(binary) do
    :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
  end

  defp parse_amz_date!(
         <<year::binary-4, month::binary-2, day::binary-2, "T", hour::binary-2, minute::binary-2,
           second::binary-2, "Z">>
       ) do
    NaiveDateTime.new!(
      String.to_integer(year),
      String.to_integer(month),
      String.to_integer(day),
      String.to_integer(hour),
      String.to_integer(minute),
      String.to_integer(second)
    )
  end
end

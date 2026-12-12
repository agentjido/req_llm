defmodule ReqLLM.Providers.AmazonBedrock.Auth do
  @moduledoc false

  import ReqLLM.Providers.AmazonBedrock.Endpoint, only: [service: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter

  @dialyzer :no_match

  @aws_credential_keys [:api_key, :access_key_id, :secret_access_key, :session_token, :region]
  @sigv4_stripped_headers [
    "authorization",
    "x-amz-date",
    "x-amz-content-sha256",
    "x-amz-security-token",
    "x-amz-s3session-token",
    "host"
  ]
  @sigv4_passthrough_opts [
    :unsigned_headers,
    :uri_escape_path,
    :apply_checksum_header,
    :auth_scheme,
    :s3express_session
  ]

  @doc false

  def extract_aws_credentials(opts, model, operation) do
    passed_creds =
      opts |> normalize_provider_options!(model, operation) |> passed_aws_credentials()

    other_opts = Keyword.drop(opts, @aws_credential_keys)

    creds =
      cond do
        passed_creds[:api_key] ->
          %{
            api_key: passed_creds[:api_key],
            region: passed_creds[:region] || System.get_env("AWS_REGION") || "us-east-1"
          }

        passed_creds[:access_key_id] && passed_creds[:secret_access_key] ->
          AWSAuthAdapter.from_map(passed_creds)

        env_api_key = System.get_env("AWS_BEARER_TOKEN_BEDROCK") ->
          %{
            api_key: env_api_key,
            region: passed_creds[:region] || System.get_env("AWS_REGION") || "us-east-1"
          }

        true ->
          with_region(AWSAuthAdapter.from_env(), passed_creds[:region])
      end

    {creds, other_opts}
  end

  defp normalize_provider_options!(opts, model, operation) do
    with {:ok, namespaced, _warnings} <-
           ReqLLM.Provider.Options.Namespace.normalize(AmazonBedrock, operation, model, opts),
         {:ok, normalized} <-
           ReqLLM.Provider.Options.normalize_flat_provider_options(AmazonBedrock, namespaced) do
      normalized
    else
      {:error, error} -> raise error
    end
  end

  defp passed_aws_credentials(opts) do
    Enum.flat_map(@aws_credential_keys, fn key ->
      case opts[key] || get_in(opts, [:provider_options, key]) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  defp with_region(nil, _region), do: nil
  defp with_region(creds, nil), do: creds
  defp with_region(creds, region), do: %{creds | region: region}

  @doc false

  def validate_aws_credentials!(nil) do
    raise ArgumentError, """
    AWS credentials required for Bedrock. Please provide either:

    1. API Key (simplest):
       AWS_BEARER_TOKEN_BEDROCK=... (environment variable)
       or api_key: "..." (option)

    2. IAM Credentials:
       AWS_ACCESS_KEY_ID=...
       AWS_SECRET_ACCESS_KEY=...
       or access_key_id: "...", secret_access_key: "..."
    """
  end

  def validate_aws_credentials!(%{api_key: api_key}) when is_binary(api_key), do: :ok

  def validate_aws_credentials!(%{api_key: _}) do
    raise ArgumentError, "API key must be a non-empty string"
  end

  def validate_aws_credentials!(aws_creds) do
    cond do
      AWSAuthAdapter.credentials?(aws_creds) and is_nil(Map.get(aws_creds, :access_key_id)) ->
        raise_missing_aws_credentials!()

      AWSAuthAdapter.credentials?(aws_creds) and is_nil(Map.get(aws_creds, :secret_access_key)) ->
        raise_missing_aws_credentials!()

      true ->
        :ok
    end
  end

  defp raise_missing_aws_credentials! do
    raise ArgumentError, """
    AWS credentials required for Bedrock. Please provide either:

    1. API Key (simplest):
       AWS_BEARER_TOKEN_BEDROCK=... (environment variable)
       or api_key: "..." (option)

    2. IAM Credentials:
       AWS_ACCESS_KEY_ID=...
       AWS_SECRET_ACCESS_KEY=...
       or access_key_id: "...", secret_access_key: "..."
    """
  end

  @doc false

  def extract_region(aws_creds) do
    case aws_creds do
      %{region: r} when is_binary(r) -> r
      _ -> "us-east-1"
    end
  end

  @doc false

  def sign_aws_request(finch_request, %{api_key: api_key}, _base_url, endpoint, model_family)
      when is_binary(api_key) do
    normalized_headers =
      Enum.map(finch_request.headers, fn {k, v} -> {String.downcase(k), v} end)

    headers = normalized_headers ++ [api_key_header(api_key, endpoint, model_family)]
    %{finch_request | headers: headers}
  end

  def sign_aws_request(finch_request, aws_creds, base_url, endpoint, _model_family) do
    service = service(endpoint)

    if AWSAuthAdapter.credentials?(aws_creds) do
      %Finch.Request{
        method: method,
        path: path,
        headers: headers,
        body: body,
        query: query
      } = finch_request

      body_binary =
        case body do
          nil -> ""
          binary when is_binary(binary) -> binary
        end

      %URI{scheme: scheme, authority: authority} = URI.parse(base_url)
      url = "#{scheme}://#{authority}#{path}"
      url = if query && query != "", do: "#{url}?#{query}", else: url
      headers_map = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

      signed_headers =
        AWSAuthAdapter.sign_authorization_header(
          aws_creds,
          String.upcase(to_string(method)),
          url,
          service,
          headers: headers_map,
          payload: body_binary
        )

      %{finch_request | headers: signed_headers, body: body_binary}
    else
      finch_request
    end
  end

  @doc false
  @spec sigv4_before_attempt(term(), keyword()) :: (Request.t() -> Request.t())
  def sigv4_before_attempt(aws_creds, opts \\ []) when is_list(opts) do
    fn %Request{} = request ->
      sign_http_request(request, aws_creds, opts)
    end
  end

  @doc false
  @spec sign_http_request(Request.t(), term(), keyword()) :: Request.t()
  def sign_http_request(request, aws_creds, opts \\ [])

  def sign_http_request(%Request{} = request, %{api_key: api_key}, opts)
      when is_binary(api_key) and is_list(opts) do
    endpoint = Keyword.get(opts, :endpoint, :runtime)
    model_family = Keyword.get(opts, :model_family)
    {header_name, header_value} = api_key_header(api_key, endpoint, model_family)

    clean_headers =
      request.headers
      |> normalize_headers_list()
      |> Enum.reject(fn {key, _value} -> key == header_name end)

    %{request | headers: clean_headers ++ [{header_name, header_value}]}
  end

  def sign_http_request(%Request{} = request, aws_creds, opts) when is_list(opts) do
    case normalize_sigv4_credentials(aws_creds) do
      {:ok, creds} ->
        url = resolve_request_url(request)
        {body_for_request, default_payload} = normalize_body(request.body)
        payload = Keyword.get(opts, :payload, default_payload)
        clean_headers = strip_sigv4_headers(request.headers)
        method = request.method |> to_string() |> String.upcase()
        signing_opts = build_signing_opts(clean_headers, payload, opts)

        signed_headers =
          AWSAuthAdapter.sign_authorization_header(
            creds,
            method,
            url,
            resolve_service(opts),
            signing_opts
          )

        %{request | headers: Enum.sort_by(signed_headers, &elem(&1, 0)), body: body_for_request}

      :skip ->
        request
    end
  end

  defp normalize_sigv4_credentials(aws_creds) do
    cond do
      AWSAuthAdapter.credentials?(aws_creds) ->
        AWSAuthAdapter.ensure_sigv4_available!()
        {:ok, aws_creds}

      iam_credentials_map?(aws_creds) ->
        AWSAuthAdapter.ensure_sigv4_available!()
        {:ok, AWSAuthAdapter.from_map(aws_creds)}

      iam_credentials_keyword?(aws_creds) ->
        AWSAuthAdapter.ensure_sigv4_available!()
        {:ok, AWSAuthAdapter.from_map(aws_creds)}

      true ->
        :skip
    end
  end

  defp iam_credentials_map?(value) when is_map(value) do
    is_binary(Map.get(value, :access_key_id)) and is_binary(Map.get(value, :secret_access_key))
  end

  defp iam_credentials_map?(_value), do: false

  defp iam_credentials_keyword?(value) when is_list(value) do
    Keyword.keyword?(value) and is_binary(Keyword.get(value, :access_key_id)) and
      is_binary(Keyword.get(value, :secret_access_key))
  end

  defp iam_credentials_keyword?(_value), do: false

  defp resolve_service(opts) do
    case Keyword.fetch(opts, :service) do
      {:ok, service_name} -> service_name
      :error -> service(Keyword.get(opts, :endpoint, :runtime))
    end
  end

  defp build_signing_opts(headers, payload, opts) do
    base_opts = [headers: headers, payload: payload]

    base_opts =
      case Keyword.get(opts, :region) do
        nil -> base_opts
        region -> Keyword.put(base_opts, :region, region)
      end

    base_opts =
      case resolve_timestamp(opts) do
        nil -> base_opts
        timestamp -> Keyword.put(base_opts, :timestamp, timestamp)
      end

    base_opts ++ Keyword.take(opts, @sigv4_passthrough_opts)
  end

  defp resolve_timestamp(opts) do
    case Keyword.get(opts, :clock) do
      clock when is_function(clock, 0) -> normalize_timestamp(clock.())
      nil -> opts |> Keyword.get(:timestamp) |> normalize_timestamp()
    end
  end

  defp normalize_timestamp(nil), do: nil
  defp normalize_timestamp(%NaiveDateTime{} = datetime), do: datetime
  defp normalize_timestamp(%DateTime{} = datetime), do: DateTime.to_naive(datetime)

  defp normalize_body(nil), do: {nil, ""}
  defp normalize_body(body) when is_binary(body), do: {body, body}

  defp normalize_body(body) when is_list(body) do
    binary = IO.iodata_to_binary(body)
    {binary, binary}
  end

  defp normalize_body({:stream, _} = body), do: {body, :unsigned}

  defp strip_sigv4_headers(headers) do
    headers
    |> normalize_headers_list()
    |> Enum.reject(fn {key, _value} -> key in @sigv4_stripped_headers end)
  end

  defp normalize_headers_list(nil), do: []

  defp normalize_headers_list(headers) when is_list(headers) or is_map(headers) do
    Enum.map(headers, fn {key, value} ->
      {key |> to_string() |> String.downcase(:ascii), value}
    end)
  end

  defp resolve_request_url(%Request{params: nil} = request) do
    Request.build_url(%{request | params: []})
  end

  defp resolve_request_url(%Request{} = request) do
    Request.build_url(request)
  end

  defp api_key_header(api_key, :mantle, "anthropic"), do: {"x-api-key", api_key}

  defp api_key_header(api_key, _endpoint, _model_family),
    do: {"authorization", "Bearer #{api_key}"}
end

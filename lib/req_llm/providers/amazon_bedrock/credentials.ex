defmodule ReqLLM.Providers.AmazonBedrock.Credentials do
  @moduledoc false

  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter

  @dialyzer :no_match

  @aws_credential_keys [:api_key, :access_key_id, :secret_access_key, :session_token, :region]

  @type api_key_credentials :: %{api_key: term(), region: String.t()}
  @type aws_credentials :: api_key_credentials() | AWSAuthAdapter.credentials()
  @type endpoint :: :mantle | :runtime
  @type model_family :: String.t() | :converse | nil

  @spec extract_aws_credentials(keyword(), LLMDB.Model.t(), ReqLLM.Provider.operation()) ::
          {aws_credentials() | nil, keyword()}
  def extract_aws_credentials(opts, model, operation) do
    passed_creds =
      case ReqLLM.Provider.Options.Precedence.resolve(
             ReqLLM.Providers.AmazonBedrock,
             operation,
             model,
             opts
           ) do
        {:ok, normalized, _warnings} -> passed_aws_credentials(normalized)
        {:error, error} -> raise error
      end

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

  @spec validate_aws_credentials!(aws_credentials() | nil) :: :ok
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

  @spec extract_region(aws_credentials() | nil) :: String.t()
  def extract_region(aws_creds) do
    case aws_creds do
      %{region: r} when is_binary(r) -> r
      _ -> "us-east-1"
    end
  end

  @spec put_aws_sigv4(Req.Request.t(), aws_credentials(), endpoint(), model_family()) ::
          Req.Request.t()
  def put_aws_sigv4(request, %{api_key: api_key}, endpoint, model_family)
      when is_binary(api_key) do
    {name, value} = api_key_header(api_key, endpoint, model_family)
    Req.Request.put_header(request, name, value)
  end

  def put_aws_sigv4(request, aws_creds, endpoint, _model_family) do
    if AWSAuthAdapter.credentials?(aws_creds) do
      AWSAuthAdapter.attach_request(request, credentials: aws_creds, service: service(endpoint))
    else
      request
    end
  end

  @spec sign_aws_request(
          Finch.Request.t(),
          aws_credentials(),
          String.t(),
          endpoint(),
          model_family()
        ) :: Finch.Request.t()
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

  defp service(:mantle), do: "bedrock-mantle"
  defp service(:runtime), do: "bedrock"

  defp api_key_header(api_key, :mantle, "anthropic"), do: {"x-api-key", api_key}

  defp api_key_header(api_key, _endpoint, _model_family),
    do: {"authorization", "Bearer #{api_key}"}
end

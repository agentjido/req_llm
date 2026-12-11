defmodule ReqLLM.Providers.AmazonBedrock.STS do
  @moduledoc """
  AWS Security Token Service (STS) integration for AssumeRole.

  Provides temporary credentials via AssumeRole without requiring ex_aws.
  Uses lightweight tag extraction for XML parsing and existing ex_aws_auth for signing.

  ## Usage

      # AssumeRole with base credentials
      {:ok, temp_creds} = STS.assume_role(
        role_arn: "arn:aws:iam::123456789012:role/MyRole",
        role_session_name: "my-session",
        access_key_id: "AKIA...",
        secret_access_key: "...",
        region: "us-east-1"
      )

      # Use temporary credentials with Bedrock
      model = ReqLLM.model("amazon_bedrock:anthropic.claude-3-sonnet-20240229-v1:0",
        access_key_id: temp_creds.access_key_id,
        secret_access_key: temp_creds.secret_access_key,
        session_token: temp_creds.session_token,
        region: "us-east-1"
      )
  """

  alias ReqLLM.HTTP.Operation
  alias ReqLLM.HTTP.Response
  alias ReqLLM.Providers.AmazonBedrock.Auth
  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter

  @doc """
  Assume an AWS IAM role and get temporary credentials.

  ## Options

    * `:role_arn` (required) - ARN of the role to assume
    * `:role_session_name` (required) - Name for the role session
    * `:access_key_id` (required) - AWS access key ID of the caller
    * `:secret_access_key` (required) - AWS secret access key of the caller
    * `:session_token` - Optional AWS session token when chaining from temporary credentials
    * `:region` - AWS region (default: "us-east-1")
    * `:duration_seconds` - Session duration in seconds (default: 3600, max: 43200)
    * `:external_id` - External ID for role assumption
    * `:policy` - IAM policy to further restrict permissions (JSON string)
    * `:http_options` - Optional `ReqLLM.HTTP.Client` options (including `:adapter`)

  ## Returns

    * `{:ok, credentials}` - Map with access_key_id, secret_access_key, session_token, expiration
    * `{:error, reason}` - Error details

  ## Examples

      {:ok, creds} = STS.assume_role(
        role_arn: "arn:aws:iam::123456789012:role/MyRole",
        role_session_name: "bedrock-session",
        access_key_id: System.get_env("AWS_ACCESS_KEY_ID"),
        secret_access_key: System.get_env("AWS_SECRET_ACCESS_KEY")
      )

      # creds = %{
      #   access_key_id: "ASIAXXX...",
      #   secret_access_key: "xxx...",
      #   session_token: "xxx...",
      #   expiration: ~U[2025-10-14 12:00:00Z]
      # }
  """
  @spec assume_role(keyword()) :: {:ok, map()} | {:error, term()}
  def assume_role(opts) do
    with {:ok, validated_opts} <- validate_options(opts),
         {:ok, response_body} <- call_sts(validated_opts) do
      parse_credentials(response_body)
    end
  end

  defp validate_options(opts) do
    required = [:role_arn, :role_session_name, :access_key_id, :secret_access_key]

    missing =
      Enum.filter(required, fn key ->
        is_nil(Keyword.get(opts, key))
      end)

    if missing == [] do
      {:ok, opts}
    else
      {:error, {:missing_required_options, missing}}
    end
  end

  defp call_sts(opts) do
    region = Keyword.get(opts, :region, "us-east-1")
    endpoint = "https://sts.#{region}.amazonaws.com/"
    body = opts |> build_params() |> URI.encode_query()

    with {:ok, http_options} <- Operation.fetch_http_options(opts) do
      creds =
        AWSAuthAdapter.credentials_struct(
          access_key_id: opts[:access_key_id],
          secret_access_key: opts[:secret_access_key],
          session_token: opts[:session_token],
          region: region
        )

      [
        method: :post,
        url: endpoint,
        headers: [{"content-type", "application/x-www-form-urlencoded"}],
        body: body,
        before_attempt: Auth.sigv4_before_attempt(creds, service: "sts", region: region),
        decode_body: false,
        retry: false
      ]
      |> Operation.build_request()
      |> Operation.execute(
        [
          http_options: http_options,
          opts: opts,
          on_transport_error: &{:http_error, &1}
        ],
        &handle_sts_response/1
      )
    end
  end

  defp handle_sts_response(%Response{status: 200, body: response_body}), do: {:ok, response_body}

  defp handle_sts_response(%Response{status: status, body: response_body}),
    do: {:error, {:sts_api_error, status, response_body}}

  defp build_params(opts) do
    base_params = [
      {"Action", "AssumeRole"},
      {"Version", "2011-06-15"},
      {"RoleArn", opts[:role_arn]},
      {"RoleSessionName", opts[:role_session_name]}
    ]

    base_params
    |> maybe_add_param("DurationSeconds", opts[:duration_seconds])
    |> maybe_add_param("ExternalId", opts[:external_id])
    |> maybe_add_param("Policy", opts[:policy])
  end

  defp maybe_add_param(params, _key, nil), do: params
  defp maybe_add_param(params, key, value), do: params ++ [{key, to_string(value)}]

  @doc """
  Parse AWS STS AssumeRole XML response into credentials.

  Exposed for testing purposes.

  ## Examples

      xml = "<AssumeRoleResponse>...</AssumeRoleResponse>"
      {:ok, creds} = STS.parse_credentials(xml)
  """
  @spec parse_credentials(String.t()) :: {:ok, map()} | {:error, term()}
  def parse_credentials(xml_body) when is_binary(xml_body) do
    access_key_id = extract_text(xml_body, "AccessKeyId")
    secret_access_key = extract_text(xml_body, "SecretAccessKey")
    session_token = extract_text(xml_body, "SessionToken")
    expiration = extract_text(xml_body, "Expiration")

    if access_key_id && secret_access_key && session_token do
      {:ok,
       %{
         access_key_id: access_key_id,
         secret_access_key: secret_access_key,
         session_token: session_token,
         expiration: parse_timestamp(expiration)
       }}
    else
      {:error, {:parse_error, "Missing credential fields in response"}}
    end
  rescue
    e -> {:error, {:xml_parse_error, e}}
  end

  # Extract text content from XML element by tag matching
  defp extract_text(xml_body, tag) do
    open_tag = "<#{tag}>"
    close_tag = "</#{tag}>"

    case :binary.match(xml_body, open_tag) do
      {start, _} ->
        start = start + byte_size(open_tag)

        case :binary.match(xml_body, close_tag, [{:scope, {start, byte_size(xml_body) - start}}]) do
          {finish, _} ->
            xml_body
            |> binary_part(start, finish - start)
            |> String.trim()

          :nomatch ->
            nil
        end

      :nomatch ->
        nil
    end
  end

  # Parse ISO8601 timestamp
  defp parse_timestamp(nil), do: nil

  defp parse_timestamp(timestamp_str) do
    case DateTime.from_iso8601(timestamp_str) do
      {:ok, datetime, _} -> datetime
      {:error, _} -> nil
    end
  end
end

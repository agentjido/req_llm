defmodule ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter do
  @moduledoc false

  @aws_auth_module :"Elixir.AWSAuth"
  @credentials_module :"Elixir.AWSAuth.Credentials"
  @event_stream_module :"Elixir.AWSAuth.EventStream"
  @req_module :"Elixir.AWSAuth.Req"

  @dependency_error """
  AWS Bedrock IAM, STS, and bidirectional streaming require the ex_aws_auth dependency.
  Please add {:ex_aws_auth, "~> 1.6"} to your mix.exs dependencies.
  """

  @type credentials :: struct()
  @type signed_headers ::
          [{String.t(), String.t()}] | %{optional(String.t()) => String.t() | [String.t()]}

  @spec dependency_error() :: String.t()
  def dependency_error, do: @dependency_error

  @spec ensure_available!() :: :ok
  def ensure_available! do
    ensure_loaded!(@credentials_module)
    ensure_loaded!(@aws_auth_module)
    ensure_loaded!(@event_stream_module)
    ensure_loaded!(@req_module)
    :ok
  end

  @spec from_map(map() | keyword()) :: credentials()
  def from_map(map) do
    call(@credentials_module, :from_map, [map])
  end

  @spec from_env() :: credentials() | nil
  def from_env do
    call(@credentials_module, :from_env, [])
  end

  @spec credentials_struct(Enumerable.t()) :: credentials()
  def credentials_struct(fields) do
    struct(ensure_loaded!(@credentials_module), fields)
  end

  @spec credentials?(term()) :: boolean()
  def credentials?(value) do
    is_map(value) and Map.get(value, :__struct__) == @credentials_module
  end

  @spec attach_request(Req.Request.t(), keyword()) :: Req.Request.t()
  def attach_request(request, opts) do
    call(@req_module, :attach, [request, opts])
  end

  @spec sign_authorization_header(
          credentials(),
          String.t(),
          String.t(),
          String.t() | nil,
          keyword()
        ) :: signed_headers()
  def sign_authorization_header(credentials, method, url, service, opts) do
    call(@aws_auth_module, :sign_authorization_header, [credentials, method, url, service, opts])
  end

  @spec event_stream_sign_message(
          credentials(),
          String.t(),
          String.t(),
          binary(),
          DateTime.t() | NaiveDateTime.t()
        ) :: {binary(), String.t()}
  def event_stream_sign_message(credentials, service, prior_signature, payload, datetime) do
    call(@event_stream_module, :sign_message, [
      credentials,
      service,
      prior_signature,
      payload,
      datetime
    ])
  end

  @spec event_stream_encode_string_header(String.t(), String.t()) :: binary()
  def event_stream_encode_string_header(name, value) do
    call(@event_stream_module, :encode_string_header, [name, value])
  end

  @spec event_stream_encode_message(binary(), binary()) :: binary()
  def event_stream_encode_message(headers, payload) do
    call(@event_stream_module, :encode_message, [headers, payload])
  end

  defp call(module, function, args) do
    module
    |> ensure_loaded!()
    |> apply(function, args)
  end

  defp ensure_loaded!(module) do
    case Code.ensure_loaded(module) do
      {:module, loaded_module} -> loaded_module
      {:error, _reason} -> raise @dependency_error
    end
  end
end

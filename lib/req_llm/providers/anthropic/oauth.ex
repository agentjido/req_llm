defmodule ReqLLM.Providers.Anthropic.OAuth do
  @moduledoc false

  alias ReqLLM.OAuth

  @client_id "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
  @token_url "https://platform.claude.com/v1/oauth/token"

  @spec refresh(map(), keyword() | map()) :: {:ok, map()} | {:error, String.t()}
  def refresh(credentials, opts \\ []) when is_map(credentials) do
    refresh_token = credentials[:refresh] || credentials["refresh"]

    if blank?(refresh_token) do
      {:error, "Anthropic OAuth credentials are missing a refresh token"}
    else
      OAuth.refresh_token(
        "Anthropic",
        [
          url: @token_url,
          headers: [{"content-type", "application/json"}],
          json: %{
            grant_type: "refresh_token",
            client_id: @client_id,
            refresh_token: refresh_token
          }
        ],
        opts
      )
    end
  end

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(nil), do: true
  defp blank?(_value), do: false
end

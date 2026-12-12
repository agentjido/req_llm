defmodule ReqLLM.Providers.OpenAI.OAuth do
  @moduledoc false

  alias ReqLLM.OAuth

  @client_id "app_EMoamEEZ73f0CkXaXp7hrann"
  @token_url "https://auth.openai.com/oauth/token"
  @jwt_claim_path "https://api.openai.com/auth"

  @spec refresh(map(), keyword() | map()) :: {:ok, map()} | {:error, String.t()}
  def refresh(credentials, opts \\ []) when is_map(credentials) do
    refresh_token = credentials[:refresh] || credentials["refresh"]

    with {:ok, tokens} <-
           OAuth.refresh_token(
             "OpenAI",
             [
               url: @token_url,
               headers: [{"content-type", "application/x-www-form-urlencoded"}],
               form: [
                 grant_type: "refresh_token",
                 refresh_token: refresh_token,
                 client_id: @client_id
               ]
             ],
             opts
           ) do
      {:ok, Map.put(tokens, "accountId", account_id_from_token(tokens["access"]))}
    end
  end

  @spec account_id_from_token(String.t() | nil) :: String.t() | nil
  def account_id_from_token(token) when is_binary(token) do
    case String.split(token, ".") do
      [_header, payload, _signature] ->
        with {:ok, decoded} <- Base.url_decode64(payload, padding: false),
             {:ok, claims} <- Jason.decode(decoded),
             %{"chatgpt_account_id" => account_id} when is_binary(account_id) <-
               get_in(claims, [@jwt_claim_path]) do
          account_id
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def account_id_from_token(_token), do: nil
end

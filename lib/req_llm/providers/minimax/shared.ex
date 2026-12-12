defmodule ReqLLM.Providers.Minimax.Shared do
  @moduledoc false

  def check_http_status(%{status: 200}, _reason), do: :ok

  def check_http_status(resp, reason) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: reason,
       status: resp.status,
       headers: ReqLLM.HTTP.Response.take_headers(resp, ["retry-after"]),
       response_body: resp.body
     )}
  end

  def status_error(body, default) when is_map(body) do
    case status(body, default) do
      {code, reason} ->
        {:error,
         ReqLLM.Error.API.Response.exception(reason: reason, status: code, response_body: body)}

      nil ->
        :ok
    end
  end

  def status_error(_body, _default), do: :ok

  def status(body, default) do
    case get_in(body, ["base_resp", "status_code"]) do
      code when is_integer(code) and code != 0 ->
        message = get_in(body, ["base_resp", "status_msg"]) || default
        {code, "MiniMax error #{code}: #{message}"}

      _ ->
        nil
    end
  end

  def option(opts, key) do
    case Map.get(opts, key) do
      nil -> nested_option(Map.get(opts, :provider_options), key)
      value -> value
    end
  end

  defp nested_option(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp nested_option(opts, key) when is_map(opts), do: Map.get(opts, key)
  defp nested_option(_, _), do: nil
end

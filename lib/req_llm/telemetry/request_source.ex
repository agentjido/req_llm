defmodule ReqLLM.Telemetry.RequestSource do
  @moduledoc """
  Extracts the upstream server (`address`, `port`, `path`) from a request
  representation for the telemetry context's `server` map.

  Handles `ReqLLM.HTTP.Request`, `URI`, and `ReqLLM.Streaming.Fixtures.HTTPContext`.
  Anything else returns `%{}`.
  """

  alias ReqLLM.HTTP.Request

  @doc """
  Returns the server map for `source`. Keys are atoms; absent fields are
  dropped. Returns `%{}` when the source carries no usable URL.
  """
  @spec server(term()) :: map()
  def server(%Request{url: nil, base_url: nil}), do: %{}

  def server(%Request{} = request) do
    request
    |> Request.build_uri()
    |> server()
  end

  def server(%URI{host: nil, path: path}) when path in [nil, ""], do: %{}

  def server(%URI{} = uri) do
    port = if is_binary(uri.host) and uri.host != "", do: uri.port

    %{}
    |> put_present(:address, uri.host)
    |> put_present(:port, port)
    |> put_present(:path, sanitize_path(uri.path))
  end

  def server(%{__struct__: ReqLLM.Streaming.Fixtures.HTTPContext, url: url})
      when is_binary(url) and url != "" do
    url
    |> URI.parse()
    |> server()
  end

  def server(_source), do: %{}

  defp sanitize_path(path) when is_binary(path) do
    Regex.replace(~r{(/projects/)[^/]+}, path, "\\1{project_id}")
  end

  defp sanitize_path(path), do: path

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end

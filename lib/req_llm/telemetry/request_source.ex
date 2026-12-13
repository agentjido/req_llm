defprotocol ReqLLM.Telemetry.RequestSource do
  @moduledoc """
  Extracts the upstream server (`address`, `port`, `path`) from a request
  representation for the telemetry context's `server` map.

  Handles `ReqLLM.HTTP.Request`, `URI`, and `ReqLLM.Streaming.Fixtures.HTTPContext`.
  Anything else returns `%{}`.
  """

  @fallback_to_any true

  @doc """
  Returns the server map for `source`. Keys are atoms; absent fields are
  dropped. Returns `%{}` when the source carries no usable URL.
  """
  @spec server(t()) :: map()
  def server(source)
end

defimpl ReqLLM.Telemetry.RequestSource, for: Any do
  def server(_source), do: %{}
end

defimpl ReqLLM.Telemetry.RequestSource, for: ReqLLM.HTTP.Request do
  alias ReqLLM.HTTP.Request

  def server(%Request{url: nil, base_url: nil}), do: %{}

  def server(request),
    do: request |> Request.endpoint_uri() |> ReqLLM.Telemetry.RequestSource.server()
end

defimpl ReqLLM.Telemetry.RequestSource, for: ReqLLM.Streaming.Fixtures.HTTPContext do
  def server(%{url: url}) when is_binary(url) and url != "" do
    url |> URI.parse() |> ReqLLM.Telemetry.RequestSource.server()
  end

  def server(_source), do: %{}
end

defimpl ReqLLM.Telemetry.RequestSource, for: URI do
  def server(%URI{host: nil, path: path}) when path in [nil, ""], do: %{}

  def server(%URI{} = uri) do
    port = if is_binary(uri.host) and uri.host != "", do: uri.port

    %{}
    |> put_present(:address, uri.host)
    |> put_present(:port, port)
    |> put_present(:path, sanitize_path(uri.path))
  end

  defp sanitize_path(path) when is_binary(path) do
    Regex.replace(~r{(/projects/)[^/]+}, path, "\\1{project_id}")
  end

  defp sanitize_path(path), do: path

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end

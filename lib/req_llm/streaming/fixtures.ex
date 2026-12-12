defmodule ReqLLM.Streaming.Fixtures do
  @moduledoc false

  defmodule HTTPContext do
    @moduledoc """
    Lightweight HTTP context for streaming operations.
    """

    alias ReqLLM.FixtureCapture

    @http_methods Map.new(~w(get post put patch delete head options)a, &{Atom.to_string(&1), &1})

    @derive Jason.Encoder
    defstruct [:url, :method, :req_headers, :status, :resp_headers]

    @type http_method :: :get | :post | :put | :patch | :delete | :head | :options | :unknown
    @type t :: %__MODULE__{
            url: String.t(),
            method: http_method(),
            req_headers: map(),
            status: integer() | nil,
            resp_headers: map() | nil
          }

    @spec new(String.t(), http_method(), map() | list()) :: t()
    def new(url, method, headers) do
      %__MODULE__{url: url, method: method, req_headers: FixtureCapture.redact_headers(headers)}
    end

    @spec update_response(t(), integer(), map() | list()) :: t()
    def update_response(%__MODULE__{} = context, status, headers) do
      %{context | status: status, resp_headers: FixtureCapture.redact_headers(headers)}
    end

    @spec from_finch_request(Finch.Request.t()) :: t()
    def from_finch_request(%Finch.Request{scheme: scheme, host: host, port: port} = req) do
      port_part = if {scheme, port} in [{:https, 443}, {:http, 80}], do: "", else: ":#{port}"
      new("#{scheme}://#{host}#{port_part}#{req.path}", normalize_method(req.method), req.headers)
    end

    defp normalize_method(m) when is_binary(m) do
      Map.get(@http_methods, String.downcase(m), :unknown)
    end

    defp normalize_method(m) when is_atom(m), do: normalize_method(Atom.to_string(m))
    defp normalize_method(_), do: :unknown
  end

  def replay_path(model, opts), do: with_fixtures(:no_fixture, & &1.replay_path(model, opts))
  def capture_path(model, opts), do: with_fixtures(nil, & &1.capture_path(model, opts))

  defp with_fixtures(default, fun) do
    case Code.ensure_loaded(ReqLLM.Test.Fixtures) do
      {:module, mod} -> fun.(mod)
      {:error, _} -> default
    end
  end

  @spec canonical_json_from_finch_request(Finch.Request.t()) :: map()
  def canonical_json_from_finch_request(%Finch.Request{body: body}) do
    case body do
      nil -> %{}
      binary when is_binary(binary) -> decode_json_body(binary)
      {:stream, _} -> %{streaming_body: true}
      iodata when is_list(iodata) -> iodata |> IO.iodata_to_binary() |> decode_json_body()
      other -> %{unknown_body: inspect(other)}
    end
  rescue
    _ -> %{}
  end

  defp decode_json_body(binary) do
    case Jason.decode(binary) do
      {:ok, json} -> json
      {:error, _} -> %{raw_body: binary}
    end
  end
end

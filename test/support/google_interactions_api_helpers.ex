defmodule ReqLLM.Test.Google.InteractionsAPIHelpers do
  @moduledoc """
  Shared HTTP plug, adapter, SSE framing, and process-link helpers for Google Interactions API
  tests.
  """

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTP.Test, as: HTTPTest

  defmodule SSEPlug do
    @moduledoc false

    def init(opts), do: opts

    def call(conn, opts) do
      owner = Keyword.fetch!(opts, :owner)
      events = Keyword.get(opts, :events, [])
      resume_events = Keyword.get(opts, :resume_events, [])
      conn = Plug.Conn.fetch_query_params(conn)

      case {conn.method, conn.request_path} do
        {"POST", "/v1/interactions"} ->
          {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
          send(owner, {:post_stream, conn.req_headers, Jason.decode!(raw_body)})
          send_sse(conn, events)

        {"GET", "/v1/interactions/" <> id} ->
          send(owner, {:get_resume, id, conn.query_params, conn.req_headers})

          if Keyword.get(opts, :v1_not_found, false) do
            Plug.Conn.send_resp(
              conn,
              404,
              Jason.encode!(%{"error" => %{"message" => "Not found"}})
            )
          else
            case {conn.query_params["stream"], Keyword.get(opts, :lookup_body)} do
              {nil, %{} = body} ->
                conn
                |> Plug.Conn.put_resp_content_type("application/json")
                |> Plug.Conn.send_resp(200, Jason.encode!(body))

              _ ->
                send_sse(conn, resume_events)
            end
          end

        {"GET", "/v1beta/interactions/" <> id} ->
          send(owner, {:get_resume_v1beta, id, conn.query_params, conn.req_headers})
          send_sse(conn, Keyword.get(opts, :v1beta_resume_events, resume_events))
      end
    end

    defp send_sse(conn, frames) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      Enum.reduce_while(frames, conn, fn frame, acc ->
        case Plug.Conn.chunk(acc, frame) do
          {:ok, next_conn} -> {:cont, next_conn}
          {:error, _} -> {:halt, acc}
        end
      end)
    end
  end

  @doc """
  Builds a pure `Plug.Conn` JSON responder for Bandit-backed integration tests.
  """
  @spec inline_json_plug((map() -> {non_neg_integer(), term()})) ::
          (Plug.Conn.t() -> Plug.Conn.t())
  def inline_json_plug(responder) when is_function(responder, 1) do
    fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)

      decoded_body =
        case raw_body do
          "" -> nil
          json -> Jason.decode!(json)
        end

      conn = Plug.Conn.fetch_query_params(conn)
      {status, resp_body} = responder.(%{conn: conn, body: decoded_body})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp_body))
    end
  end

  @doc """
  Builds a `ReqLLM.HTTP.Client` 1-arity JSON adapter callback for `http_options: [adapter: ...]`.

  Passes `%{request: req, method: method, path: path, query_params: params, headers: headers,
  body: decoded_body}` to `responder` and encodes `{status, resp_body}` via
  `ReqLLM.HTTP.Test.json/2`.
  """
  @spec inline_json_adapter((map() -> {non_neg_integer(), term()})) ::
          (Request.t() -> {:ok, Response.t()})
  def inline_json_adapter(responder) when is_function(responder, 1) do
    fn %Request{} = request ->
      uri = Request.build_uri(request)
      query_params = if(uri.query, do: URI.decode_query(uri.query), else: %{})

      payload = %{
        request: request,
        method: request.method |> to_string() |> String.upcase(),
        path: uri.path || "/",
        query_params: query_params,
        headers: request.headers,
        body: decode_adapter_request_body(request)
      }

      {status, resp_body} = responder.(payload)
      HTTPTest.json(status, resp_body)
    end
  end

  @spec sse_frame(map(), String.t() | nil) :: String.t()
  def sse_frame(payload, event_id) when is_map(payload) do
    id_line = if(event_id, do: "id: #{event_id}\n", else: "")
    "event: #{payload["event_type"]}\n#{id_line}data: #{Jason.encode!(payload)}\n\n"
  end

  @spec await_extra_links([pid()], [pid()], non_neg_integer()) :: [pid()]
  def await_extra_links(links_before, expected, attempts \\ 30) do
    {:links, links_now} = Process.info(self(), :links)
    extra = Enum.sort(links_now -- links_before)
    expected_sorted = Enum.sort(expected)

    if extra == expected_sorted or attempts <= 0 do
      extra
    else
      Process.sleep(10)
      await_extra_links(links_before, expected, attempts - 1)
    end
  end

  defp decode_adapter_request_body(%Request{body: body})
       when is_binary(body) and body != "" do
    Jason.decode!(body)
  end

  defp decode_adapter_request_body(%Request{body: body})
       when is_list(body) and body != [] do
    body |> IO.iodata_to_binary() |> Jason.decode!()
  end

  defp decode_adapter_request_body(%Request{options: %{json: json}}) when not is_nil(json) do
    json |> Jason.encode!() |> Jason.decode!()
  end

  defp decode_adapter_request_body(%Request{}), do: nil
end

defmodule ReqLLM.HTTP.OperationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.{Operation, Request, Response}

  defp request(status, opts \\ []) do
    adapter = fn _ -> {:ok, Response.new(status: status, body: "raw")} end

    Operation.build_request(
      [url: "https://example.invalid", adapter: adapter, retry: false] ++ opts
    )
  end

  test "raw errors stay available for a provider to inspect" do
    req = request(403, post_decode: fn _ -> flunk("decoded HTTP failure") end)
    assert {:ok, %Response{status: 403, body: "raw"}} = Operation.request(req)

    assert {:ok, :denied} =
             Operation.execute(req, fn %Response{status: 403} -> {:ok, :denied} end)
  end

  test "raw requests only rescue when asked" do
    req = Request.put_option(request(200), :adapter, fn _ -> raise "adapter error" end)
    assert_raise RuntimeError, "adapter error", fn -> Operation.request(req) end

    assert {:error, %RuntimeError{message: "adapter error"}} =
             Operation.request(req, rescue: true)
  end

  test "auxiliary decoding sees the processed response and the original request" do
    req =
      request(200, post_decode: fn %Response{body: "raw"} = resp -> %{resp | body: "updated"} end)

    assert :ok = Operation.execute(req, fn ^req, %Response{body: "updated"} -> :ok end)

    assert {:error, {:decode, :invalid}} =
             Operation.execute(req, [on_decode_error: &{:decode, &1}], fn _ ->
               {:error, :invalid}
             end)
  end

  test "expired requests never reach the adapter or decoder" do
    req = Request.put_option(request(200), :adapter, fn _ -> flunk("dispatch") end)
    deadline = %{timeout: 80, expires_at: System.monotonic_time(:millisecond) - 1}
    opts = [deadline: deadline, on_transport_error: &{:timeout, &1.timeout}]

    assert {:error, {:timeout, 80}} = Operation.execute(req, opts, fn _ -> flunk("decode") end)
  end

  test "telemetry resolves the endpoint without encoding transport parameters" do
    req =
      Request.new(
        base_url: fn -> "https://example.invalid/api" end,
        url: "/v1",
        params: [token: %{opaque: true}]
      )

    assert %{address: "example.invalid", port: 443, path: "/api/v1"} =
             ReqLLM.Telemetry.RequestSource.server(req)

    assert_raise Protocol.UndefinedError, fn -> Request.build_uri(req) end
  end
end

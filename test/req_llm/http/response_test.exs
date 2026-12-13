defmodule ReqLLM.HTTP.ResponseTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Error.API.JSONDecode
  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.HTTP.Response

  describe "new/1 and header/private helpers" do
    test "constructs from %Finch.Response{}, keyword lists, and maps with lowercase headers" do
      finch_resp = %Finch.Response{
        status: 201,
        headers: [{"Content-Type", "application/json"}, {"X-Tag", "a"}, {"x-tag", "b"}],
        body: ~s({"id":1}),
        trailers: [{"X-Checksum", "deadbeef"}]
      }

      resp = Response.new(finch_resp)

      assert resp.status == 201
      assert resp.raw_body == ~s({"id":1})
      assert Response.get_header(resp, "content-type") == "application/json"
      assert Response.get_header(resp, "X-TAG") == "a"
      assert Response.get_headers(resp, "x-tag") == ["a", "b"]

      assert Response.take_headers(resp, ["Content-Type", "x-tag"]) == [
               {"content-type", "application/json"},
               {"x-tag", "a"},
               {"x-tag", "b"}
             ]

      assert resp.trailers == [{"x-checksum", "deadbeef"}]
    end

    test "updates headers and private metadata" do
      resp =
        Response.new(status: 200, headers: [{"x-a", "1"}, {"x-b", "2"}])
        |> Response.put_header("X-A", "updated")
        |> Response.delete_header("X-B")
        |> Response.put_private(:source, :live)

      assert Response.get_header(resp, "x-a") == "updated"
      assert Response.get_header(resp, "x-b") == nil
      assert Response.get_private(resp, :source) == :live
      assert Response.get_private(resp, :missing, :none) == :none
    end
  end

  describe "retry_after_ms/1" do
    test "parses integer seconds" do
      resp = Response.new(status: 429, headers: [{"Retry-After", "3"}])
      assert Response.retry_after_ms(resp) == 3_000

      zero = Response.new(status: 429, headers: [{"retry-after", "0"}])
      assert Response.retry_after_ms(zero) == 0

      invalid = Response.new(status: 429, headers: [{"retry-after", "-1"}])
      assert Response.retry_after_ms(invalid) == nil
      assert Response.retry_after_ms([{"retry-after", "not-a-date"}]) == nil
    end

    test "parses future and past RFC-7231 HTTP-dates" do
      future_secs = System.os_time(:second) + 10
      future_date = format_rfc7231_date(future_secs)

      resp = Response.new(status: 429, headers: [{"retry-after", future_date}])
      ms = Response.retry_after_ms(resp)

      assert is_integer(ms)
      assert ms > 0 and ms <= 10_000

      past_resp =
        Response.new(
          status: 429,
          headers: [{"retry-after", "Wed, 21 Oct 2015 07:28:00 GMT"}]
        )

      assert Response.retry_after_ms(past_resp) == nil
    end
  end

  describe "decompress/2" do
    test "defaults to compressed: false no-op" do
      payload = :zlib.gzip("hello world")

      resp =
        Response.new(
          status: 200,
          headers: [{"content-encoding", "gzip"}],
          body: payload
        )

      assert {:ok, unchanged} = Response.decompress(resp)
      assert unchanged.body == payload
      assert Response.get_header(unchanged, "content-encoding") == "gzip"
    end

    test "decompresses gzip and x-gzip when compressed: true and strips content-encoding" do
      for encoding <- ["gzip", "x-gzip"] do
        resp =
          Response.new(
            status: 200,
            headers: [{"content-encoding", encoding}, {"content-type", "application/json"}],
            body: :zlib.gzip(~s({"ok":true}))
          )

        assert {:ok, decompressed} = Response.decompress(resp, compressed: true)
        assert decompressed.body == ~s({"ok":true})
        assert Response.get_header(decompressed, "content-encoding") == nil
        assert {:ok, decoded} = Response.decode_body(decompressed)
        assert decoded.body == %{"ok" => true}
      end
    end

    test "skips decompression when raw: true" do
      payload = :zlib.gzip(~s({"ok":true}))

      resp =
        Response.new(
          status: 200,
          headers: [{"content-encoding", "gzip"}],
          body: payload
        )

      assert {:ok, same} = Response.decompress(resp, compressed: true, raw: true)
      assert same.body == payload
    end

    test "rejects payloads exceeding max_decompressed_bytes and corrupt payloads" do
      big_payload = :zlib.gzip(String.duplicate("a", 2048))

      bomb_resp =
        Response.new(
          status: 200,
          headers: [{"content-encoding", "gzip"}],
          body: big_payload
        )

      assert {:error, %ResponseError{}} =
               Response.decompress(bomb_resp, compressed: true, max_decompressed_bytes: 512)

      corrupt_resp =
        Response.new(
          status: 200,
          headers: [{"content-encoding", "gzip"}],
          body: "not-valid-gzip"
        )

      assert {:error, %ResponseError{}} = Response.decompress(corrupt_resp, compressed: true)
    end

    test "decompresses zstd when OTP supports :zstd" do
      if Code.ensure_loaded?(:zstd) and function_exported?(:zstd, :compress, 1) do
        compressed_iodata = Function.capture(:zstd, :compress, 1).(~s({"codec":"zstd"}))
        compressed = IO.iodata_to_binary(compressed_iodata)

        resp =
          Response.new(
            status: 200,
            headers: [{"content-encoding", "zstd"}, {"content-type", "application/json"}],
            body: compressed
          )

        assert {:ok, decompressed} = Response.decompress(resp, compressed: true)
        assert decompressed.body == ~s({"codec":"zstd"})
        assert Response.get_header(decompressed, "content-encoding") == nil

        iodata_resp =
          Response.new(
            status: 200,
            headers: [{"content-encoding", "zstd"}],
            body: compressed_iodata
          )

        assert {:ok, decompressed_iodata} = Response.decompress(iodata_resp, compressed: true)
        assert decompressed_iodata.body == ~s({"codec":"zstd"})
      else
        assert Response.supported_accept_encoding() == "gzip"
      end
    end
  end

  describe "decode_body/2" do
    test "decodes application/json and +json responses while preserving raw_body" do
      for content_type <- ["application/json; charset=utf-8", "application/problem+json"] do
        raw = ~s({"status":"ok","count":2})

        resp =
          Response.new(
            status: 200,
            headers: [{"content-type", content_type}],
            body: raw
          )

        assert {:ok, decoded} = Response.decode_body(resp)
        assert decoded.body == %{"status" => "ok", "count" => 2}
        assert decoded.raw_body == raw
      end
    end

    test "decodes JSON when content-encoding is identity even if compressed: false" do
      resp =
        Response.new(
          status: 200,
          headers: [{"content-type", "application/json"}, {"content-encoding", "identity"}],
          body: ~s({"identity":true})
        )

      assert {:ok, decoded} = Response.decode_body(resp, compressed: false)
      assert decoded.body == %{"identity" => true}
    end

    test "skips decoding when decode_body: false, raw: true, decoders: false, or empty body" do
      raw = ~s({"a":1})

      resp =
        Response.new(
          status: 200,
          headers: [{"content-type", "application/json"}],
          body: raw
        )

      assert {:ok, r1} = Response.decode_body(resp, decode_body: false)
      assert r1.body == raw

      assert {:ok, r2} = Response.decode_body(resp, raw: true)
      assert r2.body == raw

      assert {:ok, r3} = Response.decode_body(resp, decoders: false)
      assert r3.body == raw

      empty = Response.new(status: 204, headers: [{"content-type", "application/json"}], body: "")
      assert {:ok, r4} = Response.decode_body(empty)
      assert r4.body == ""
    end

    test "does not crash on non-JSON error pages and errors on malformed 2xx JSON" do
      bad_gateway =
        Response.new(
          status: 502,
          headers: [{"content-type", "application/json"}],
          body: "<html>502 Bad Gateway</html>"
        )

      assert {:ok, untouched} = Response.decode_body(bad_gateway)
      assert untouched.body == "<html>502 Bad Gateway</html>"
      assert untouched.raw_body == "<html>502 Bad Gateway</html>"

      malformed_200 =
        Response.new(
          status: 200,
          headers: [{"content-type", "application/json"}],
          body: "{not json"
        )

      assert {:error, %JSONDecode{}} = Response.decode_body(malformed_200)
    end
  end

  defp format_rfc7231_date(unix_seconds) do
    {{year, month, day}, {hour, minute, second}} =
      :calendar.gregorian_seconds_to_datetime(unix_seconds + 62_167_219_200)

    day_name =
      case :calendar.day_of_the_week({year, month, day}) do
        1 -> "Mon"
        2 -> "Tue"
        3 -> "Wed"
        4 -> "Thu"
        5 -> "Fri"
        6 -> "Sat"
        7 -> "Sun"
      end

    month_name =
      elem(
        {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"},
        month - 1
      )

    :io_lib.format(
      "~s, ~2..0B ~s ~4..0B ~2..0B:~2..0B:~2..0B GMT",
      [day_name, day, month_name, year, hour, minute, second]
    )
    |> IO.iodata_to_binary()
  end

  test "partial decompression keeps unknown encodings and checks inflated size across chunks" do
    bytes = String.duplicate("a", 100_000)

    resp =
      Response.new(
        status: 200,
        body: :zlib.gzip(bytes),
        headers: [{"content-encoding", "custom, identity, gzip"}],
        private: [a: 1]
      )

    assert Response.new(resp) == resp
    assert Response.get_headers(resp.headers, "content-encoding") == ["custom, identity, gzip"]

    assert {:ok, decoded} =
             Response.decompress(resp, compressed: true, max_decompressed_bytes: byte_size(bytes))

    assert decoded.body == bytes
    assert Response.get_header(decoded, "content-encoding") == "custom"

    assert {:error, %ResponseError{}} =
             Response.decompress(resp,
               compressed: true,
               max_decompressed_bytes: byte_size(bytes) - 1
             )

    assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
      Response.decompress(resp, compressed: true, max_decompressed_bytes: -1)
    end
  end
end

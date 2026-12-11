defmodule ReqLLM.HTTP.Response do
  @moduledoc """
  Finch-native HTTP response representation and decoding helpers.

  Stores lowercase `[{String.t(), String.t()}]` headers and trailers, preserves
  the raw wire body on `:raw_body`, and provides RFC-7231 `Retry-After` parsing,
  bounded decompression (`gzip`, `x-gzip`, and OTP 28+ `:zstd`), and safe JSON
  body decoding.
  """

  alias ReqLLM.Error.API
  alias ReqLLM.HTTP.Request

  @default_max_decompressed_bytes 64 * 1024 * 1024

  @months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  @days %{
    "Mon" => 1,
    "Tue" => 2,
    "Wed" => 3,
    "Thu" => 4,
    "Fri" => 5,
    "Sat" => 6,
    "Sun" => 7
  }

  @type header :: {String.t(), String.t()}
  @type headers :: [header()]

  @type t :: %__MODULE__{
          status: non_neg_integer(),
          headers: headers(),
          body: term(),
          raw_body: binary() | nil,
          trailers: headers(),
          private: map()
        }

  defstruct status: 200,
            headers: [],
            body: "",
            raw_body: nil,
            trailers: [],
            private: %{}

  @doc """
  Builds a `ReqLLM.HTTP.Response` from a keyword list, map, or `%Finch.Response{}`.
  """
  @spec new(keyword() | map() | t() | Finch.Response.t()) :: t()
  def new(attrs \\ [])

  def new(%__MODULE__{} = response), do: response

  def new(%Finch.Response{} = finch_response) do
    %__MODULE__{
      status: finch_response.status,
      headers: Request.normalize_headers(finch_response.headers),
      body: finch_response.body,
      raw_body: if(is_binary(finch_response.body), do: finch_response.body),
      trailers: Request.normalize_headers(finch_response.trailers),
      private: %{}
    }
  end

  def new(attrs) when is_list(attrs) do
    attrs |> Map.new() |> new()
  end

  def new(attrs) when is_map(attrs) do
    body = Map.get(attrs, :body, "")

    raw_body =
      case Map.fetch(attrs, :raw_body) do
        {:ok, value} -> value
        :error -> if(is_binary(body), do: body)
      end

    %__MODULE__{
      status: Map.get(attrs, :status, 200),
      headers: attrs |> Map.get(:headers, []) |> Request.normalize_headers(),
      body: body,
      raw_body: raw_body,
      trailers: attrs |> Map.get(:trailers, []) |> Request.normalize_headers(),
      private: attrs |> Map.get(:private, %{}) |> normalize_map()
    }
  end

  @doc """
  Returns the first value for response header `name` (case-insensitive), or `nil`.
  """
  @spec get_header(t() | headers(), String.t() | atom()) :: String.t() | nil
  def get_header(%__MODULE__{headers: headers}, name), do: Request.get_header(headers, name)
  def get_header(headers, name) when is_list(headers), do: Request.get_header(headers, name)

  @doc """
  Returns all values for response header `name` (case-insensitive).
  """
  @spec get_headers(t() | headers(), String.t() | atom()) :: [String.t()]
  def get_headers(%__MODULE__{headers: headers}, name),
    do: Request.get_header_values(headers, name)

  def get_headers(headers, name) when is_list(headers),
    do: Request.get_header_values(headers, name)

  @doc """
  Returns `{k, v}` pairs matching any header name in `names` (case-insensitive).
  """
  @spec take_headers(t() | headers(), [String.t() | atom()]) :: headers()
  def take_headers(%__MODULE__{headers: headers}, names) when is_list(names) do
    take_headers(headers, names)
  end

  def take_headers(headers, names) when is_list(headers) and is_list(names) do
    targets = MapSet.new(names, &Request.normalize_header_name/1)

    for {name, value} <- headers,
        normalized = Request.normalize_header_name(name),
        MapSet.member?(targets, normalized) do
      {normalized, value}
    end
  end

  @doc """
  Sets header `name` to `value` on `response` (replacing existing matches).
  """
  @spec put_header(t(), String.t() | atom(), String.t() | [String.t()] | term()) :: t()
  def put_header(%__MODULE__{headers: headers} = response, name, value) do
    %{response | headers: Request.put_header_in_list(headers, name, value)}
  end

  @doc """
  Deletes all occurrences of header `name` from `response` (case-insensitive).
  """
  @spec delete_header(t(), String.t() | atom()) :: t()
  def delete_header(%__MODULE__{headers: headers} = response, name) do
    %{response | headers: Request.delete_header_in_list(headers, name)}
  end

  @doc """
  Gets a private key from `response.private`, returning `default` when absent.
  """
  @spec get_private(t(), atom(), term()) :: term()
  def get_private(%__MODULE__{private: private}, key, default \\ nil) when is_atom(key) do
    Map.get(private, key, default)
  end

  @doc """
  Stores `value` under `key` in `response.private`.
  """
  @spec put_private(t(), atom(), term()) :: t()
  def put_private(%__MODULE__{private: private} = response, key, value) when is_atom(key) do
    %{response | private: Map.put(private, key, value)}
  end

  @doc """
  Parses the `retry-after` header in milliseconds.

  Supports both non-negative integer seconds and RFC-7231 HTTP-dates. Returns
  `nil` if absent, invalid, or negative/in the past.
  """
  @spec retry_after_ms(t() | headers() | map()) :: non_neg_integer() | nil
  def retry_after_ms(%__MODULE__{} = response) do
    response |> get_header("retry-after") |> parse_retry_after()
  end

  def retry_after_ms(headers) when is_list(headers) or is_map(headers) do
    headers
    |> Request.normalize_headers()
    |> Request.get_header("retry-after")
    |> parse_retry_after()
  end

  @doc """
  Returns the `accept-encoding` header value for supported decompression codecs.
  """
  @spec supported_accept_encoding() :: String.t()
  def supported_accept_encoding do
    if zstd_available?(), do: "zstd, gzip", else: "gzip"
  end

  @doc """
  Decompresses the response body when `compressed: true` is enabled.

  Disabled by default (`compressed: false`). Supports `gzip` / `x-gzip` (`:zlib`)
  and OTP 28+ `:zstd`, bounded by `:max_decompressed_bytes` (default 64 MiB).
  """
  @spec decompress(t(), keyword() | map()) :: {:ok, t()} | {:error, Exception.t()}
  def decompress(%__MODULE__{} = response, opts \\ []) do
    compressed? = opt(opts, :compressed, false) == true
    raw? = opt(opts, :raw, false) == true

    cond do
      not compressed? or raw? ->
        {:ok, response}

      response.body in ["", []] or not (is_binary(response.body) or is_list(response.body)) ->
        {:ok, response}

      true ->
        max_bytes =
          opts
          |> opt(:max_decompressed_bytes, @default_max_decompressed_bytes)
          |> validate_max_bytes!()

        decompress_with_headers(response, max_bytes)
    end
  end

  @doc """
  Decodes JSON response bodies when `content-type` is `application/json` or `+json`.

  Preserves the raw wire bytes on `:raw_body`. Skips decoding when
  `decode_body: false`, `raw: true`, `decoders: false`, `body == ""`, `body` is
  non-binary, or `content-encoding` remains present. Non-JSON error pages (such
  as HTML 502 responses) pass through untouched.
  """
  @spec decode_body(t(), keyword() | map()) :: {:ok, t()} | {:error, Exception.t()}
  def decode_body(%__MODULE__{} = response, opts \\ []) do
    response = preserve_raw_body(response)

    cond do
      opt(opts, :raw, false) == true ->
        {:ok, response}

      opt(opts, :decode_body, true) == false ->
        {:ok, response}

      opt(opts, :decoders) == false ->
        {:ok, response}

      response.body == "" or not is_binary(response.body) ->
        {:ok, response}

      encoded_content_encoding?(response) ->
        {:ok, response}

      json_content_type?(get_header(response, "content-type")) ->
        decode_json_body(response, opt(opts, :decode_json, []))

      true ->
        {:ok, response}
    end
  end

  defp preserve_raw_body(%__MODULE__{body: body, raw_body: nil} = response)
       when is_binary(body) do
    %{response | raw_body: body}
  end

  defp preserve_raw_body(response), do: response

  defp decode_json_body(%__MODULE__{body: body, status: status} = response, decode_opts) do
    case Jason.decode(body, decode_opts) do
      {:ok, decoded} ->
        {:ok, %{response | body: decoded}}

      {:error, _error} when status not in 200..299 ->
        {:ok, response}

      {:error, %Jason.DecodeError{} = error} ->
        {:error,
         API.JSONDecode.exception(
           message: Exception.message(error),
           partial: body,
           raw_response: body,
           position: error.position
         )}
    end
  end

  defp json_content_type?(nil), do: false

  defp json_content_type?(content_type) when is_binary(content_type) do
    media_type =
      content_type
      |> String.split(";", parts: 2)
      |> List.first()
      |> String.trim()
      |> String.downcase(:ascii)

    media_type in ["application/json", "text/json"] or String.ends_with?(media_type, "+json")
  end

  defp encoded_content_encoding?(response) do
    response
    |> get_headers("content-encoding")
    |> parse_encodings()
    |> Enum.any?(&(&1 != "identity"))
  end

  defp decompress_with_headers(response, max_bytes) do
    case get_headers(response, "content-encoding") do
      [] ->
        {:ok, response}

      encoding_headers ->
        codecs = parse_encodings(encoding_headers)
        wire_body = IO.iodata_to_binary(response.body)

        case apply_codecs(codecs, wire_body, max_bytes, [], response) do
          {:ok, decompressed, remaining} ->
            updated = update_encoding_headers(%{response | body: decompressed}, remaining)
            {:ok, updated}

          {:error, _exception} = error ->
            error
        end
    end
  end

  defp update_encoding_headers(response, []) do
    response
    |> delete_header("content-encoding")
    |> delete_header("content-length")
  end

  defp update_encoding_headers(response, remaining) do
    put_header(response, "content-encoding", Enum.join(Enum.reverse(remaining), ", "))
  end

  defp apply_codecs([], body, _max_bytes, remaining, _response), do: {:ok, body, remaining}

  defp apply_codecs([codec | rest], body, max_bytes, remaining, response)
       when codec in ["gzip", "x-gzip"] do
    case gunzip_bounded(body, max_bytes, response) do
      {:ok, decompressed} -> apply_codecs(rest, decompressed, max_bytes, remaining, response)
      {:error, _exception} = error -> error
    end
  end

  defp apply_codecs(["zstd" | rest], body, max_bytes, remaining, response) do
    case zstd_module() do
      {:ok, mod} ->
        case zstd_bounded(mod, body, max_bytes, response) do
          {:ok, decompressed} ->
            apply_codecs(rest, decompressed, max_bytes, remaining, response)

          {:error, _exception} = error ->
            error
        end

      :error ->
        apply_codecs(rest, body, max_bytes, ["zstd" | remaining], response)
    end
  end

  defp apply_codecs(["identity" | rest], body, max_bytes, remaining, response) do
    apply_codecs(rest, body, max_bytes, remaining, response)
  end

  defp apply_codecs([codec | rest], body, max_bytes, remaining, response) do
    apply_codecs(rest, body, max_bytes, [codec | remaining], response)
  end

  defp gunzip_bounded(data, max_bytes, response) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 16 + 15)
      inflate_bounded(z, data, max_bytes, 0, [], response)
    rescue
      error in ErlangError ->
        {:error, decompression_error(response, "gzip", error.original)}
    after
      safe_zlib_close(z)
    end
  end

  defp inflate_bounded(z, input, max_bytes, total, acc, response) do
    case :zlib.safeInflate(z, input) do
      {:continue, output} ->
        with {:ok, new_total, new_acc} <-
               append_bounded(output, total, max_bytes, acc, response) do
          inflate_bounded(z, [], max_bytes, new_total, new_acc, response)
        end

      {:finished, output} ->
        with {:ok, _new_total, new_acc} <-
               append_bounded(output, total, max_bytes, acc, response) do
          :ok = :zlib.inflateEnd(z)
          {:ok, IO.iodata_to_binary(new_acc)}
        end
    end
  end

  defp safe_zlib_close(z) do
    :zlib.close(z)
  catch
    _, _ -> :ok
  end

  defp zstd_available?, do: match?({:ok, _mod}, zstd_module())

  defp zstd_module do
    with {:module, mod} <- Code.ensure_loaded(:zstd),
         true <-
           function_exported?(mod, :context, 1) and function_exported?(mod, :stream, 2) and
             function_exported?(mod, :finish, 2) and function_exported?(mod, :close, 1) do
      {:ok, mod}
    else
      _other -> :error
    end
  end

  defp zstd_bounded(mod, data, max_bytes, response) do
    context_fn = Function.capture(mod, :context, 1)
    stream_fn = Function.capture(mod, :stream, 2)
    finish_fn = Function.capture(mod, :finish, 2)
    close_fn = Function.capture(mod, :close, 1)
    {:ok, ctx} = context_fn.(:decompress)

    try do
      zstd_stream_bounded(stream_fn, finish_fn, ctx, data, max_bytes, 0, [], response)
    rescue
      error in ErlangError ->
        {:error, decompression_error(response, "zstd", error.original)}
    after
      safe_zstd_close(close_fn, ctx)
    end
  end

  defp zstd_stream_bounded(stream_fn, finish_fn, ctx, data, max_bytes, total, acc, response) do
    case stream_fn.(ctx, data) do
      {:continue, output} ->
        with {:ok, new_total, new_acc} <-
               append_bounded(output, total, max_bytes, acc, response) do
          zstd_finish_bounded(finish_fn, ctx, max_bytes, new_total, new_acc, response)
        end

      {:continue, remainder, output} ->
        with {:ok, new_total, new_acc} <-
               append_bounded(output, total, max_bytes, acc, response) do
          zstd_stream_bounded(
            stream_fn,
            finish_fn,
            ctx,
            remainder,
            max_bytes,
            new_total,
            new_acc,
            response
          )
        end
    end
  end

  defp zstd_finish_bounded(finish_fn, ctx, max_bytes, total, acc, response) do
    case finish_fn.(ctx, "") do
      {:done, output} ->
        with {:ok, _new_total, new_acc} <-
               append_bounded(output, total, max_bytes, acc, response) do
          {:ok, IO.iodata_to_binary(new_acc)}
        end

      {:continue, output} ->
        with {:ok, new_total, new_acc} <-
               append_bounded(output, total, max_bytes, acc, response) do
          zstd_finish_bounded(finish_fn, ctx, max_bytes, new_total, new_acc, response)
        end
    end
  end

  defp append_bounded(output, total, max_bytes, acc, response) do
    new_total = total + IO.iodata_length(output)

    if new_total > max_bytes do
      {:error, max_bytes_error(response, max_bytes)}
    else
      {:ok, new_total, [acc | output]}
    end
  end

  defp safe_zstd_close(close_fn, ctx) do
    close_fn.(ctx)
  catch
    _, _ -> :ok
  end

  defp max_bytes_error(response, max_bytes) do
    API.Response.exception(
      reason: "Decompressed response body exceeded maximum allowed size of #{max_bytes} bytes",
      status: response.status,
      headers: response.headers
    )
  end

  defp decompression_error(response, codec, reason) do
    API.Response.exception(
      reason: "Failed to decompress #{codec} response body: #{inspect(reason)}",
      status: response.status,
      headers: response.headers
    )
  end

  defp parse_encodings(values) do
    values
    |> Enum.flat_map(fn value ->
      value
      |> String.downcase(:ascii)
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
    end)
    |> Enum.reverse()
  end

  defp validate_max_bytes!(max_bytes) when is_integer(max_bytes) and max_bytes >= 0 do
    max_bytes
  end

  defp validate_max_bytes!(max_bytes) do
    raise ReqLLM.Error.Invalid.Parameter.exception(
            parameter:
              "max_decompressed_bytes must be a non-negative integer, got: #{inspect(max_bytes)}"
          )
  end

  defp parse_retry_after(nil), do: nil

  defp parse_retry_after(value) when is_binary(value) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {seconds, ""} when seconds >= 0 ->
        seconds * 1_000

      {_seconds, ""} ->
        nil

      _other ->
        parse_http_date_ms(trimmed)
    end
  end

  defp parse_http_date_ms(date_str) do
    case parse_http_date(date_str) do
      {:ok, datetime} ->
        ms = DateTime.diff(datetime, DateTime.utc_now(), :millisecond)
        if ms >= 0, do: ms

      :error ->
        nil
    end
  end

  defp parse_http_date(<<
         day_name::binary-size(3),
         ", ",
         day::binary-size(2),
         " ",
         month_name::binary-size(3),
         " ",
         year::binary-size(4),
         " ",
         time::binary-size(8),
         " GMT"
       >>) do
    with {:ok, day_of_week} <- Map.fetch(@days, day_name),
         {day_int, ""} <- Integer.parse(day),
         {:ok, month} <- Map.fetch(@months, month_name),
         {year_int, ""} <- Integer.parse(year),
         {:ok, time_val} <- Time.from_iso8601(time),
         {:ok, date} <- Date.new(year_int, month, day_int),
         true <- day_of_week == Date.day_of_week(date),
         {:ok, datetime} <- DateTime.new(date, time_val) do
      {:ok, datetime}
    else
      _other -> :error
    end
  end

  defp parse_http_date(_other), do: :error

  defp opt(opts, key, default \\ nil)
  defp opt(opts, key, default) when is_list(opts), do: Keyword.get(opts, key, default)
  defp opt(opts, key, default) when is_map(opts), do: Map.get(opts, key, default)

  defp normalize_map(nil), do: %{}
  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(list) when is_list(list), do: Map.new(list)
end

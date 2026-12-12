defmodule ReqLLM.HTTP.Multipart do
  @moduledoc """
  RFC 7578 `multipart/form-data` and `application/x-www-form-urlencoded` encoder.

  Uses an iodata fast-path when all multipart fields are in-memory values, and
  returns a constant-memory `{:stream, stream}` body with exact precomputed
  `Content-Length` when `%File.Stream{}` or sized stream parts are included.
  """

  alias ReqLLM.Error.Invalid.Parameter

  @crlf "\r\n"

  @type encoded_body :: iodata() | {:stream, Enumerable.t()}
  @type part_opt ::
          {:filename, String.t()} | {:content_type, String.t()} | {:size, non_neg_integer()}
  @type part_value :: integer() | atom() | iodata() | File.Stream.t() | Enumerable.t()
  @type part_spec :: part_value() | {part_value(), [part_opt()]}
  @type field :: {atom() | String.t(), part_spec()}

  @doc """
  Encodes multipart fields into `{:ok, content_type, body, content_length}`.

  Supports:
  - scalar binary/iodata/integer/atom values
  - `{value, [filename: ..., content_type: ..., size: ...]}` tuples
  - `%File.Stream{}` parts (detecting filename, `MIME.from_path/1`, and file size)
  - bracketed field names (such as `"expires_after[anchor]"`) with RFC 7578 escaping
  """
  @spec encode(Enumerable.t(), keyword()) ::
          {:ok, String.t(), encoded_body(), non_neg_integer() | nil} | {:error, Exception.t()}
  def encode(fields, opts \\ []) do
    boundary =
      Keyword.get_lazy(opts, :boundary, fn ->
        :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
      end)

    content_type = "multipart/form-data; boundary=#{boundary}"
    closing = ["--", boundary, "--", @crlf]

    case encode_parts(Enum.to_list(fields), boundary, [], 0, false) do
      {:ok, parts, total_size, true} ->
        stream = flatten_stream_parts(parts, closing)
        {:ok, content_type, {:stream, stream}, add_size(total_size, IO.iodata_length(closing))}

      {:ok, parts, total_size, false} ->
        iodata = [encode_parts_iodata(parts), closing]
        {:ok, content_type, iodata, total_size + IO.iodata_length(closing)}

      {:error, _exception} = error ->
        error
    end
  end

  defp validate_part_size_opt(opts) do
    case Keyword.fetch(opts, :size) do
      :error ->
        :ok

      {:ok, size} when is_nil(size) or (is_integer(size) and size >= 0) ->
        :ok

      {:ok, size} ->
        {:error,
         Parameter.exception(
           parameter: "Multipart :size must be a non-negative integer, got: #{inspect(size)}"
         )}
    end
  end

  @doc """
  Encodes key-value pairs into `application/x-www-form-urlencoded` form data.
  """
  @spec encode_form({:form, Enumerable.t()} | Enumerable.t()) ::
          {:ok, String.t(), String.t(), non_neg_integer()} | {:error, Exception.t()}
  def encode_form({:form, kv}), do: encode_form(kv)

  def encode_form(kv) when is_list(kv) or is_map(kv) do
    encoded = URI.encode_query(kv)
    {:ok, "application/x-www-form-urlencoded", encoded, byte_size(encoded)}
  rescue
    error ->
      {:error,
       Parameter.exception(parameter: "Invalid form payload: #{Exception.message(error)}")}
  end

  def encode_form(other) do
    {:error,
     Parameter.exception(
       parameter: "Form payload must be a keyword list or map, got: #{inspect(other)}"
     )}
  end

  defp encode_parts([], _boundary, acc, total_size, streaming?),
    do: {:ok, acc, total_size, streaming?}

  defp encode_parts([entry | rest], boundary, acc, total_size, streaming?) do
    case encode_part(entry, boundary) do
      {:ok, {:iodata, part_iodata, part_size}} ->
        encode_parts(
          rest,
          boundary,
          [{:iodata, part_iodata} | acc],
          add_size(total_size, part_size),
          streaming?
        )

      {:ok, {:stream, stream_chunks, part_size}} ->
        encode_parts(
          rest,
          boundary,
          [{:stream, stream_chunks} | acc],
          add_size(total_size, part_size),
          true
        )

      {:error, _exception} = error ->
        error
    end
  end

  defp encode_parts_iodata(parts_rev) do
    parts_rev
    |> Enum.reverse()
    |> Enum.map(fn {:iodata, part_iodata} -> part_iodata end)
  end

  defp flatten_stream_parts(parts_rev, closing) do
    chunks =
      parts_rev
      |> Enum.reverse()
      |> Enum.map(fn
        {:iodata, part_iodata} -> [IO.iodata_to_binary(part_iodata)]
        {:stream, part_stream} -> part_stream
      end)

    Stream.concat(chunks ++ [[IO.iodata_to_binary(closing)]])
  end

  defp encode_part({name, {value, part_opts}}, boundary)
       when (is_atom(name) or is_binary(name)) and is_list(part_opts) do
    case validate_part_size_opt(part_opts) do
      :ok ->
        do_encode_part(name, value, part_opts, boundary)

      {:error, _exception} = error ->
        error
    end
  end

  defp encode_part({name, value}, boundary) when is_atom(name) or is_binary(name) do
    encode_part({name, {value, []}}, boundary)
  end

  defp encode_part(invalid, _boundary) do
    {:error, Parameter.exception(parameter: "Invalid multipart field: #{inspect(invalid)}")}
  end

  defp do_encode_part(name, value, part_opts, boundary) do
    case resolve_part_value(value, part_opts) do
      {:ok, {:iodata, data, data_size, resolved_opts}} ->
        header = part_header(boundary, name, resolved_opts)
        part_iodata = [header, data, @crlf]
        {:ok, {:iodata, part_iodata, IO.iodata_length(header) + data_size + 2}}

      {:ok, {:stream, stream, data_size, resolved_opts}} ->
        header = part_header(boundary, name, resolved_opts)
        stream_chunks = Stream.concat([[IO.iodata_to_binary(header)], stream, [@crlf]])
        part_size = add_size(IO.iodata_length(header) + 2, data_size)
        {:ok, {:stream, stream_chunks, part_size}}

      {:error, _exception} = error ->
        error
    end
  end

  defp resolve_part_value(value, opts) when is_integer(value) do
    binary = Integer.to_string(value)
    {:ok, {:iodata, binary, byte_size(binary), maybe_infer_content_type(opts)}}
  end

  defp resolve_part_value(value, opts) when is_atom(value) and not is_nil(value) do
    binary = Atom.to_string(value)
    {:ok, {:iodata, binary, byte_size(binary), maybe_infer_content_type(opts)}}
  end

  defp resolve_part_value(value, opts) when is_binary(value) or is_list(value) do
    {:ok, {:iodata, value, IO.iodata_length(value), maybe_infer_content_type(opts)}}
  end

  defp resolve_part_value(%File.Stream{} = stream, opts) do
    filename = Keyword.get(opts, :filename, Path.basename(stream.path))

    case file_stream_size(stream, opts) do
      {:ok, size} ->
        resolved_opts =
          opts
          |> Keyword.put_new(:filename, filename)
          |> Keyword.put_new_lazy(:content_type, fn -> MIME.from_path(filename) end)

        {:ok, {:stream, stream, size, resolved_opts}}

      {:error, _exception} = error ->
        error
    end
  end

  defp resolve_part_value(stream, opts) do
    if streamable_enumerable?(stream) do
      {:ok, {:stream, stream, Keyword.get(opts, :size), maybe_infer_content_type(opts)}}
    else
      {:error,
       Parameter.exception(parameter: "Unsupported multipart field value: #{inspect(stream)}")}
    end
  end

  defp streamable_enumerable?(value) when is_struct(value) or is_function(value, 2) do
    Enumerable.impl_for(value) != nil
  end

  defp streamable_enumerable?(_value), do: false

  defp file_stream_size(%File.Stream{path: path}, opts) do
    case Keyword.get(opts, :size) do
      size when is_integer(size) ->
        {:ok, size}

      nil ->
        case File.stat(path) do
          {:ok, %{size: size}} ->
            {:ok, size}

          {:error, reason} ->
            msg = "Could not stat multipart file #{inspect(path)}: #{reason}"
            {:error, Parameter.exception(parameter: msg)}
        end
    end
  end

  defp maybe_infer_content_type(opts) do
    case Keyword.get(opts, :filename) do
      filename when is_binary(filename) and filename != "" ->
        Keyword.put_new_lazy(opts, :content_type, fn -> MIME.from_path(filename) end)

      _other ->
        opts
    end
  end

  defp part_header(boundary, name, opts) do
    escaped_name = name |> to_string() |> escape_form_param()

    filename_param =
      case opts[:filename] do
        nil -> []
        filename -> ["; filename=\"", escape_form_param(filename), "\""]
      end

    content_type_header =
      case opts[:content_type] do
        nil -> []
        content_type -> ["content-type: ", escape_form_param(content_type), @crlf]
      end

    [
      "--",
      boundary,
      @crlf,
      "content-disposition: form-data; name=\"",
      escaped_name,
      "\"",
      filename_param,
      @crlf,
      content_type_header,
      @crlf
    ]
  end

  defp escape_form_param(value) when is_binary(value) do
    URI.encode(value, &(&1 not in [?", ?\r, ?\n]))
  end

  defp add_size(nil, _other), do: nil
  defp add_size(_other, nil), do: nil
  defp add_size(size1, size2), do: size1 + size2
end

defmodule ReqLLM.Test.Wire do
  @moduledoc """
  Versioned captures for public test inputs. Keep request matching separate from
  the response bytes. Only record into an explicit staging directory.
  """

  alias ReqLLM.Test.Transcript

  @format "reqllm-wire-2"
  @request_headers ~w(content-type anthropic-version anthropic-beta openai-beta)
  @response_headers ~w(content-type retry-after)
  @key_pattern ~r/(?<![A-Za-z0-9_\/-])(?:(?:sk-(?:ant-|or-|proj-)|AIza)[A-Za-z0-9_-]{12,}|(?:sk_|xai-|AQ\.)[A-Za-z0-9_-]{24,})/
  @private ~r/(?:bearer\s+\S+|[?&](?:key|api[_-]?key|xi?-api-key|x-goog-api-key|token|x-amz-signature|signature|sig|access_token)=|"(?:authorization|api[_-]?key|xi?-api-key|x-goog-api-key|access_token|client_secret|cookie|set-cookie)"\s*:)/i

  def enabled? do
    System.get_env("REQ_LLM_FIXTURE_FORMAT", "wire") == "wire" and
      System.get_env("REQ_LLM_BILLING_RUN") in [nil, ""]
  end

  def staging!(path) do
    root = System.get_env("REQ_LLM_FIXTURE_RECORD_ROOT")

    unless is_binary(root) and root != "" and
             String.starts_with?(Path.expand(path), Path.expand(root) <> "/") and
             not String.starts_with?(Path.expand(path), ReqLLM.Test.FixturePath.root() <> "/") do
      raise "Wire recording requires a separate REQ_LLM_FIXTURE_RECORD_ROOT"
    end

    if File.exists?(path), do: raise("Refusing to replace a recorded exchange")
    :ok
  end

  def write!(path, doc) do
    staging!(path)
    json = Jason.encode!(doc, pretty: true) <> "\n"
    safe!(json)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, json, [:exclusive])
  end

  def payload(bytes) when is_binary(bytes) do
    safe!(bytes)

    field =
      if String.valid?(bytes), do: %{"raw" => bytes}, else: %{"base64" => Base.encode64(bytes)}

    Map.put(field, "sha256", digest(bytes))
  end

  def bytes!(doc) do
    bytes =
      case Map.take(doc, ["raw", "base64"]) do
        %{"raw" => value} = m when map_size(m) == 1 and is_binary(value) -> value
        %{"base64" => value} = m when map_size(m) == 1 -> Base.decode64!(value)
        _ -> raise "Missing or ambiguous fixture payload"
      end

    if digest(bytes) != doc["sha256"], do: raise("Changed fixture bytes")
    safe!(bytes)
    bytes
  end

  def digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp safe!(bytes) do
    if Regex.match?(@key_pattern, bytes) or Regex.match?(@private, bytes),
      do: raise("Refusing sensitive fixture content")

    :ok
  end

  def request(method, url, headers, body) do
    url = to_string(url)
    safe!(url)
    safe!(URI.decode(url))
    if URI.parse(url).userinfo, do: raise("Refusing credentials in URL")
    selected = select(headers, @request_headers)
    {headers, input} = input(selected, body)
    safe!(Jason.encode!(input))
    safe!(Jason.encode!(headers))

    %{
      "method" => String.upcase(to_string(method)),
      "url" => url,
      "headers" => headers,
      "canonical_json" => input
    }
  end

  def request(%Req.Request{} = req), do: request(req.method, req.url, req.headers, req.body)

  defp input(%{"content-type" => "multipart/form-data; boundary=" <> boundary} = headers, body)
       when byte_size(boundary) > 0 do
    data =
      body
      |> IO.iodata_to_binary()
      |> :binary.replace("--" <> boundary, "--fixture-boundary", [:global])

    {Map.put(headers, "content-type", "multipart/form-data"),
     %{"multipart_sha256" => digest(data)}}
  end

  defp input(headers, nil), do: {headers, nil}

  defp input(headers, bytes) when is_list(bytes) or is_binary(bytes) do
    bytes = IO.iodata_to_binary(bytes)

    case Jason.decode(bytes) do
      {:ok, json} -> {headers, json}
      _ -> {headers, %{"body_sha256" => digest(bytes)}}
    end
  end

  defp select(headers, names) do
    for {k, v} <- headers, name = String.downcase(to_string(k)), name in names, into: %{} do
      {name, Enum.join(List.wrap(v), ", ")}
    end
  end

  defp response_headers("trustedrouter", headers) do
    selected = select(headers, @response_headers)

    case select(headers, ["x-usage-cost"]) do
      %{"x-usage-cost" => value} ->
        if Regex.match?(~r/\A[0-9]+(?:\.[0-9]+)?\z/, value),
          do: Map.put(selected, "x-usage-cost", value),
          else: selected

      _ ->
        selected
    end
  end

  defp response_headers("xai", headers) do
    selected = select(headers, @response_headers)

    case select(headers, ["x-watermark"]) do
      %{"x-watermark" => value} when value in ["true", "false"] ->
        Map.put(selected, "x-watermark", value)

      _ ->
        selected
    end
  end

  defp response_headers(_, headers), do: select(headers, @response_headers)

  def http(spec, request, status, headers, chunks, stream?, at \\ DateTime.utc_now()) do
    [provider, _] = String.split(spec, ":", parts: 2)

    unless select(headers, ["content-encoding"])["content-encoding"] in [nil, "identity"],
      do: raise("Refusing encoded response before secret checks")

    body = IO.iodata_to_binary(chunks)
    if body == "", do: raise("Empty fixture response")

    response =
      Map.merge(payload(body), %{
        "status" => status,
        "headers" => response_headers(provider, headers),
        "lengths" => Enum.map(chunks, &byte_size/1)
      })

    doc = %{
      "format" => @format,
      "provider" => provider,
      "model_spec" => spec,
      "captured_at" => DateTime.to_iso8601(at),
      "transport" => if(stream?, do: "finch", else: "req"),
      "request" => request,
      "response" => response
    }

    decode!(doc)
    doc
  end

  def decode!(
        %{
          "format" => @format,
          "provider" => provider,
          "model_spec" => spec,
          "transport" => transport,
          "response" => res,
          "request" => req
        } = doc
      )
      when transport in ["req", "finch"] do
    true = String.starts_with?(spec, provider <> ":")
    {:ok, time, _} = DateTime.from_iso8601(doc["captured_at"])
    body = bytes!(res)
    %{"headers" => headers, "status" => status, "lengths" => lengths} = res
    true = status in 100..599 and headers == response_headers(provider, headers)
    true = req["headers"] == select(req["headers"], @request_headers)
    safe!(Jason.encode!(req))
    stream? = transport == "finch"
    if body == "", do: raise("Empty fixture response")

    {data, rest} =
      Enum.map_reduce(lengths, body, fn n, bytes ->
        if not is_integer(n) or n < 0 or n > byte_size(bytes),
          do: raise("Invalid fixture chunk size")

        {{:data, binary_part(bytes, 0, n)}, binary_part(bytes, n, byte_size(bytes) - n)}
      end)

    if rest != "", do: raise("Incomplete fixture chunk index")
    if stream? and provider == "anthropic", do: complete_messages!(body)
    if stream? and provider in ["openai", "xai"], do: complete_openai!(req["url"], body)
    if stream? and provider == "google", do: complete_gemini!(req["url"], body)
    headers = Map.to_list(headers)

    Transcript.new(
      provider: String.to_existing_atom(provider),
      model_spec: spec,
      captured_at: time,
      request: %{
        method: req["method"],
        url: req["url"],
        headers: req["headers"],
        canonical_json: req["canonical_json"]
      },
      response_meta: %{status: status, headers: headers, streaming: stream?, wire: true},
      events: [{:status, status}, {:headers, headers}] ++ data ++ [{:done, :ok}]
    )
  end

  defp complete_gemini!(url, body) do
    if String.ends_with?(URI.parse(url).path || "", ":streamGenerateContent") do
      events = ReqLLM.Streaming.SSE.parse_sse_binary(body)

      complete? =
        Enum.reduce_while(events, false, fn
          %{data: %{"error" => _}}, _ ->
            {:halt, false}

          %{data: %{"candidates" => [_ | _] = candidates}}, _ ->
            {:cont,
             Enum.all?(
               candidates,
               &match?(%{"finishReason" => s} when is_binary(s) and s != "", &1)
             )}

          %{data: %{"usageMetadata" => _}}, finished ->
            {:cont, finished}

          _, _ ->
            {:halt, false}
        end)

      unless complete?, do: raise("Incomplete Gemini stream")
    end
  end

  defp complete_openai!(url, body) do
    path = URI.parse(url).path || ""
    events = ReqLLM.Streaming.SSE.parse_sse_binary(body)

    complete? =
      cond do
        String.ends_with?(path, "/chat/completions") ->
          Enum.any?(events, &match?(%{data: %{"choices" => _}}, &1)) and
            match?(%{data: "[DONE]"}, List.last(events))

        String.ends_with?(path, "/responses") ->
          match?([%{data: %{"type" => "response.created"}} | _], events) and
            match?(
              %{data: %{"type" => t}} when t in ["response.completed", "response.incomplete"],
              List.last(events)
            )

        true ->
          true
      end

    if not complete? or Enum.any?(events, &openai_error?/1), do: raise("Incomplete OpenAI stream")
  end

  defp openai_error?(%{data: %{"error" => error}}) when not is_nil(error), do: true
  defp openai_error?(%{data: %{"type" => type}}), do: type in ["error", "response.failed"]
  defp openai_error?(_), do: false

  defp complete_messages!(body) do
    events = ReqLLM.Streaming.SSE.parse_sse_binary(body)

    with [%{data: %{"type" => "message_start"}} | rest] <- events,
         %{data: %{"type" => "message_stop"}} <- List.last(rest),
         true <- Enum.any?(rest, &stop_reason?/1),
         false <- Enum.any?(rest, &match?(%{data: %{"type" => "error"}}, &1)) do
      :ok
    else
      _ -> raise "Incomplete Anthropic stream"
    end
  end

  defp stop_reason?(%{data: %{"type" => "message_delta", "delta" => %{"stop_reason" => reason}}}),
    do: is_binary(reason) and reason != ""

  defp stop_reason?(_), do: false

  def verify!(t, spec, req, streaming?) do
    case verify(t, spec, req, streaming?) do
      :ok -> :ok
      {:error, :fixture_identity} -> raise "Wrong fixture model or transport"
      {:error, {:fixture_mismatch, key}} -> raise "Fixture request mismatch in #{key}"
    end
  end

  def verify(t, spec, req, streaming?) do
    if t.model_spec == spec and t.response_meta.streaming == streaming? do
      Enum.find_value(t.request, :ok, fn {key, value} ->
        if Map.fetch(req, Atom.to_string(key)) !== {:ok, value},
          do: {:error, {:fixture_mismatch, key}}
      end)
    else
      {:error, :fixture_identity}
    end
  end
end

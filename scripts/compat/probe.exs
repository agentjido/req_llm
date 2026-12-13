# Run in separate BEAM instances for the V1 and V2 builds.
Application.put_env(:req_llm, :load_dotenv, false)
Application.put_env(:req_llm, :warn_unverified_models, false)
{:ok, _} = Application.ensure_all_started(:req_llm)
Logger.configure(level: :emergency)
:replay = ReqLLM.Test.Fixtures.mode()

defmodule CompatProbe do
  alias ReqLLM.{Context, Response, StreamResponse}
  alias ReqLLM.Streaming.Decoder
  alias ReqLLM.Test.Transcript

  @v2 Code.ensure_loaded?(ReqLLM.HTTP.Request)
  @scenarios ~w(basic streaming usage token_limit tool_round_trip_1 object_basic multi_tool no_tool tool_round_trip_2 object_streaming reasoning_basic reasoning_streaming context_append_2 context_append_1)
  @skip_public ~w(amazon_bedrock google_vertex github_copilot llmapi)

  def run(root) do
    paths =
      Path.wildcard(Path.join(root, "*/*/*.json"))
      |> Enum.filter(&(Path.basename(&1, ".json") in @scenarios))

    decoded = Map.new(paths, fn path -> {Path.relative_to(path, root), decode(path, root)} end)

    public =
      for path <- paths,
          name = Path.relative_to(path, root),
          String.ends_with?(name, "streaming.json"),
          hd(Path.split(name)) not in @skip_public,
          File.stat!(path).size > 0,
          into: %{},
          do: {name, monitor_replay(path, root)}

    %{decoder: decoded, public: public}
  end

  defp monitor_replay(path, root) do
    parent = self()
    {pid, ref} = spawn_monitor(fn -> send(parent, {self(), replay(path, root)}) end)

    receive do
      {^pid, row} ->
        Process.demonitor(ref, [:flush])
        row

      {:DOWN, ^ref, :process, ^pid, {e, _}} when is_atom(e) ->
        %{result: :exit, reason: e}

      {:DOWN, ^ref, :process, ^pid, _} ->
        %{result: :exit}
    after
      10000 ->
        Process.exit(pid, :kill)
        %{result: :timeout}
    end
  end

  defp replay(path, root) do
    try do
      [provider, dir, scenario] = Path.split(Path.relative_to(path, root))
      test = Path.basename(scenario, ".json")
      t = Transcript.read!(path)

      model =
        case {provider, dir} do
          {"google", _} ->
            case Regex.run(~r{/models/([^:/?]+)}, t.request.url || "") do
              [_, id] -> provider <> ":" <> id
              _ -> t.model_spec
            end

          {"anthropic", "claude_" <> _} ->
            provider <> ":" <> String.replace(dir, "_", "-")

          _ ->
            if String.starts_with?(t.model_spec, provider <> ":"),
              do: t.model_spec,
              else: provider <> ":" <> dir
        end

      opts = [
        fixture: test,
        max_tokens: 500,
        api_key: "offline",
        base_url: "http://127.0.0.1:1",
        max_retries: 0,
        receive_timeout: 3000
      ]

      model =
        if (provider == "anthropic" or provider == "xai") and
             (not File.exists?(ReqLLM.Test.Fixtures.replay_file(model, test)) or
                File.read!(ReqLLM.Test.Fixtures.replay_file(model, test)) != File.read!(path)) do
          {:ok, catalog_model} = ReqLLM.model(model)

          id =
            if provider == "xai",
              do: "grok-4.20-non-reasoning",
              else: String.replace(dir, "_", "-")

          %{catalog_model | id: id}
        else
          model
        end

      {:fixture, actual_path} = ReqLLM.Test.Fixtures.replay_path(model, opts)
      true = File.read!(actual_path) == File.read!(path)

      result =
        if test == "object_streaming" do
          schema = [
            name: [type: :string, required: true, doc: "Person's full name"],
            age: [type: :pos_integer, required: true, doc: "Person's age in years"],
            occupation: [type: :string, doc: "Person's job or profession"]
          ]

          ReqLLM.stream_object(model, "Generate a software engineer profile", schema, opts)
        else
          ReqLLM.stream_text(model, "Hello world!", opts)
        end

      case result do
        {:ok, s} ->
          out = StreamResponse.to_response(s)
          project(out)

        {:error, e} ->
          project({:error, e})
      end
    rescue
      e -> %{result: "raised", reason: inspect(e.__struct__)}
    catch
      kind, _ -> %{result: "caught", reason: to_string(kind)}
    end
  end

  defp decode(path, root) do
    name = Path.relative_to(path, root)

    try do
      t = Transcript.read!(path)
      [prov, dir, scenario] = Path.split(name)
      provider = String.to_existing_atom(prov)
      {:ok, mod} = ReqLLM.provider(provider)
      Code.ensure_loaded!(mod)

      id =
        case String.split(t.model_spec, ":", parts: 2) do
          [_, n] when n not in ["", "unknown"] -> n
          _ -> dir
        end

      id =
        case {prov, Regex.run(~r{/models/([^:/?]+)}, t.request.url || "")} do
          {"google", [_, id]} -> id
          _ -> id
        end

      m =
        case ReqLLM.model({provider, id, []}) do
          {:ok, m} ->
            m

          _ ->
            %LLMDB.Model{
              provider: provider,
              id: id,
              model: id,
              provider_model_id: id
            }
        end

      if String.contains?(scenario, "streaming") do
        stream(t, m, mod)
      else
        buffered(t, m, mod, if(String.starts_with?(scenario, "object"), do: :object, else: :chat))
      end
    rescue
      e -> %{result: "raised", reason: inspect(e.__struct__)}
    catch
      kind, _ -> %{result: "caught", reason: to_string(kind)}
    end
  end

  defp stream(t, m, mod) do
    d = Decoder.new(provider_mod: mod, model: m, provider_opts: [])

    {all, d} =
      Enum.map_reduce(Transcript.data_chunks(t), d, fn raw, d ->
        case Decoder.decode(raw, d) do
          {:ok, chunks, _, d} -> {chunks, d}
          {:error, _, _} -> throw(:decode)
        end
      end)

    {fl, _, d} = Decoder.flush_protocol(d)
    {extra, _} = Decoder.flush_provider(d)
    chunks = Enum.concat(all) ++ fl ++ extra

    meta =
      Enum.reduce(chunks, %{}, fn ch, acc ->
        if ch.type == :meta, do: Map.merge(acc, ch.metadata || %{}), else: acc
      end)

    {:ok, h} = StreamResponse.MetadataHandle.start_link(fn -> meta end)

    st = %StreamResponse{
      stream: chunks,
      model: m,
      context: Context.new(),
      metadata_handle: h,
      cancel: fn -> :ok end
    }

    result =
      try do
        project(StreamResponse.to_response(st))
      after
        StreamResponse.MetadataHandle.stop(h)
      end

    Map.merge(result, %{
      chunks: length(chunks),
      order: hash(Enum.map(chunks, &{&1.type, &1.text, &1.name, &1.arguments})),
      types: Enum.frequencies_by(chunks, & &1.type),
      terminal: Map.get(meta, :finish_reason)
    })
  end

  defp buffered(t, m, mod, op) do
    body = Transcript.joined_data(t)

    body =
      case Jason.decode(body) do
        {:ok, map} -> map
        _ -> body
      end

    ctx = Context.new([Context.user("probe")])
    options = %{model: m.id, operation: op, context: ctx, stream: false, provider_options: []}

    priv = %{
      model: m,
      req_llm_model: m,
      operation: op,
      context: ctx,
      options: Map.to_list(options)
    }

    url = URI.parse("http://127.0.0.1:1" <> (URI.parse(t.request.url || "").path || "/"))
    status = t.response_meta[:status] || 200

    result =
      if @v2 do
        req =
          apply(ReqLLM.HTTP.Request, :new, [
            [method: :post, url: URI.to_string(url), options: options, private: priv]
          ])

        resp = apply(ReqLLM.HTTP.Response, :new, [[status: status, body: body]])
        mod.decode_response(req, resp)
      else
        req = struct!(Req.Request, method: :post, url: url, options: options, private: priv)
        resp = struct!(Req.Response, status: status, body: body)

        case mod.decode_response({req, resp}) do
          {_, %{__struct__: Req.Response, body: data}} -> {:ok, data}
          {_, e} -> {:error, e}
        end
      end

    case result do
      {:ok, %Response{} = response} when m.provider in [:google, :google_vertex] ->
        ids = Enum.map(Response.tool_calls(response), & &1.id)
        wire = Transcript.joined_data(t)

        normalized =
          Enum.map(ids, fn id ->
            if is_binary(id) and Regex.match?(~r/^tool_call_[0-9]+$/, id) and
                 not String.contains?(wire, id),
               do: {:generated, Enum.find_index(ids, &(&1 == id))},
               else: id
          end)

        %{project(result) | tool_ids: Enum.map(normalized, &hash/1)}

      _ ->
        project(result)
    end
  end

  defp project({:ok, %Response{} = response}) do
    tools = Response.tool_calls(response)

    %{
      result: :response,
      text: hash(Response.text(response)),
      thinking: hash(Response.thinking(response)),
      usage: hash(response.usage),
      object: hash(response.object),
      finish: response.finish_reason,
      model: response.model,
      roles: if(response.context, do: Enum.map(response.context.messages, & &1.role)),
      tool_values: Enum.map(tools, &hash(&1.function)),
      tool_ids: Enum.map(tools, &hash(&1.id)),
      error: hash(response.error)
    }
  end

  defp project({:error, %{__struct__: type}}), do: %{result: :error, reason: inspect(type)}
  defp project({:error, _}), do: %{result: :error}
  defp project(_), do: %{result: :other}

  defp hash(value),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic])) |> Base.encode16()
end

[root, output] = System.argv()
File.write!(output, Jason.encode!(CompatProbe.run(root)))

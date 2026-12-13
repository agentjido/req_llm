Application.put_env(:req_llm, :load_dotenv, false)
Application.put_env(:req_llm, :warn_unverified_models, false)
{:ok, _} = Application.ensure_all_started(:req_llm)
Logger.configure(level: :emergency)

unless Code.ensure_loaded?(ReqLLM.Test.StreamContractFixtures) do
  Code.require_file("../../test/support/stream_contract_fixtures.ex", __DIR__)
end

defmodule WireComparison do
  alias ReqLLM.{Response, StreamResponse}
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures

  def run(measure \\ false) do
    _ = ReqLLM.model!("anthropic:claude-sonnet-4-5")

    for family <- [:openai_chat, :openai_responses, :anthropic, :google],
        scenario <- [:text, :reasoning, :tool_call, :usage],
        mode <- [:buffered, :stream],
        options <- if(measure, do: [:defaults, :v1, :native, :map], else: [:defaults, :v1]),
        into: %{} do
      name = Enum.join([family, scenario, mode, options], "/")
      run = fn -> request(family, scenario, mode, options) end
      {name, if(measure, do: measure(name, run, options), else: run.())}
    end
  end

  @calls [
    {ReqLLM.Provider.Options, :validate_http_entries!, 1},
    {ReqLLM.Provider.HTTPRequest, :extract_http_options, 1},
    {ReqLLM.Provider.HTTPRequest, :transport_options, 4},
    {ReqLLM.HTTP.Pool, :resolve_finch_options, 2},
    {ReqLLM.HTTP.Client, :build_finch_request, 2},
    {ReqLLM.HTTP.Request, :run_before_attempt, 1},
    {ReqLLM.HTTP.Client, :apply_finch_request_hooks, 2},
    {ReqLLM.HTTP.Request, :build_uri, 1}
  ]

  defp measure(label, run, options) do
    for {mod, _, _} = call <- @calls do
      Code.ensure_loaded!(mod)
      1 = :erlang.trace_pattern(call, true, [:call_count])
    end

    expected = if options == :defaults, do: 0, else: 1
    %{custom_headers: ^expected, response: %{text: _}} = run.()

    for {_, name, _} = call <- @calls, into: %{} do
      {:call_count, count} = :erlang.trace_info(call, :call_count)
      target = if name == :validate_http_entries!, do: expected, else: 1

      if name != :build_uri and count != target do
        raise "#{label} called #{name} #{count} times. Expected #{target}."
      end

      {name, count}
    end
  after
    for call <- @calls, do: :erlang.trace_pattern(call, false, [:call_count])
  end

  defp request(family, scenario, mode, options) do
    model = Fixtures.model(family)
    {:ok, _} = ReqLLM.model(model)
    peer = Fixtures.serve(reply(family, scenario, mode))

    opts =
      Fixtures.request_options(family, peer.url) ++
        Fixtures.scenario_options(scenario) ++ extra(options)

    result =
      case mode do
        :buffered ->
          ReqLLM.generate_text(model, "Say hello", opts)

        :stream ->
          with {:ok, stream} <- ReqLLM.stream_text(model, "Say hello", opts),
               do: StreamResponse.to_response(stream)
      end

    ref = peer.ref

    receive do
      {:peer_request, ^ref, head} ->
        [request_line | _] = String.split(head, "\r\n")
        route = request_line |> String.split() |> Enum.at(1) |> URI.parse() |> Map.fetch!(:path)
        headers = length(Regex.scan(~r/^x-compat:\s*present\r?$/mi, head))
        %{route: route, custom_headers: headers, response: project(result)}
    after
      2000 -> raise "The request did not reach the loopback server"
    end
  end

  defp extra(:defaults), do: []
  defp extra(:map), do: [http_options: Map.new(extra(:v1)[:req_http_options])]
  defp extra(:native), do: [http_options: extra(:v1)[:req_http_options]]

  defp extra(:v1),
    do: [
      req_http_options: [
        receive_timeout: 5000,
        finch: [pool_timeout: 4000],
        headers: [{"x-compat", "present"}]
      ]
    ]

  defp reply(family, scenario, :buffered), do: {:json, Fixtures.buffered_body(family, scenario)}

  defp reply(family, scenario, :stream) do
    events = Fixtures.stream_events(family, scenario)
    {:stream, Fixtures.stream_content_type(family), Fixtures.encode_stream(family, events)}
  end

  defp project({:ok, response}) do
    %{
      text: Response.text(response),
      thinking: Response.thinking(response),
      finish: response.finish_reason,
      roles: Enum.map(response.context.messages, & &1.role),
      usage: Map.drop(response.usage || %{}, [:cost]),
      calls: Enum.map(Response.tool_calls(response), & &1.function)
    }
  end

  defp project({:error, error}), do: %{error: inspect(error.__struct__)}
end

case System.argv() do
  ["--work"] ->
    samples = WireComparison.run(true)
    IO.puts("#{map_size(samples)} local calls")

    for mode <- ["buffered", "stream"] do
      values = for {key, counts} <- samples, String.contains?(key, "/#{mode}/"), do: counts

      ranges =
        for name <- Map.keys(hd(values)),
            into: %{},
            do: {name, values |> Enum.map(&Map.fetch!(&1, name)) |> Enum.min_max()}

      IO.inspect(ranges, label: mode, width: 300)
    end

  [_root, out] ->
    File.write!(out, Jason.encode!(WireComparison.run()))
end

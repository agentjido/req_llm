# Run in a separate VM after MIX_ENV=test mix compile.
# elixir -pa '_build/test/lib/*/ebin' maintainer/request_work.exs
defmodule ReqLLM.RequestWork do
  @behaviour ReqLLM.Router
  defstruct [:model]

  @impl true
  def resolve(router, _request), do: {:ok, router.model}

  @calls [
    {ReqLLM.Context, :normalize, 2},
    {ReqLLM.Message, :valid?, 1},
    {ReqLLM.Provider.Options.Namespace, :normalize, 4},
    {ReqLLM.Provider.Options.Defaults, :merge, 4},
    {ReqLLM.Providers.Google.InteractionsAPI, :resolve_mode, 1}
  ]

  def run do
    Application.load(:req_llm)
    Application.ensure_all_started(:telemetry)
    ReqLLM.Providers.initialize()

    IO.puts(
      "provider scenario route context messages namespaces defaults google_mode body_sha256"
    )

    for {provider, id} <- [
          openai: "gpt-4o-mini",
          anthropic: "claude-sonnet-4-5",
          google: "gemini-2.5-flash",
          groq: "llama-3.1-8b-instant"
        ],
        {scenario, size, extra} <- [
          {:basic, 1, []},
          {:history, 1000, []},
          {:system, 10, [system_prompt: "System"]},
          {:clear, 10, [tools: []]}
        ] do
      model = LLMDB.Model.new!(%{id: id, provider: provider})
      messages = Enum.map(1..size, &ReqLLM.Context.user("Message #{&1}"))
      direct = measure(model, messages, extra)
      routed = measure(%__MODULE__{model: model}, messages, extra)
      {_, body} = direct
      {_, ^body} = routed

      for {route, {counts, hash}} <- [direct: direct, routed: routed] do
        IO.puts(Enum.join([provider, scenario, route] ++ counts ++ [hash], " "))
      end
    end
  end

  defp measure(model, messages, extra) do
    stop = fn req -> throw({:prepared, IO.iodata_to_binary(req.body)}) end
    opts = [api_key: "test", base_url: "http://127.0.0.1:1", http_options: [adapter: stop]]

    for {module, _, _} = call <- @calls do
      Code.ensure_loaded!(module)
      1 = :erlang.trace_pattern(call, true, [:call_count])
    end

    ReqLLM.generate_text(model, messages, opts ++ extra)
    raise "Request did not reach the local adapter"
  catch
    {:prepared, body} ->
      counts =
        for call <- @calls do
          {:call_count, count} = :erlang.trace_info(call, :call_count)
          count
        end

      {counts, Base.encode16(:crypto.hash(:sha256, body), case: :lower)}
  after
    for call <- @calls, do: :erlang.trace_pattern(call, false, [:call_count])
  end
end

ReqLLM.RequestWork.run()

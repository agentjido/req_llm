# Run in a separate VM after MIX_ENV=test mix compile.
# elixir -pa '_build/test/lib/*/ebin' maintainer/request_work.exs --options
defmodule ReqLLM.RequestWork do
  @behaviour ReqLLM.Router
  defstruct [:model]

  alias ReqLLM.Test

  @impl true
  def resolve(router, _request), do: {:ok, router.model}

  @calls [
    {ReqLLM.Context, :normalize, 2},
    {ReqLLM.Message, :valid?, 1},
    {ReqLLM.Provider.Options.Namespace, :normalize, 5},
    {ReqLLM.Provider.Options.Defaults, :merge, 3},
    {ReqLLM.Providers.Google.InteractionsAPI, :resolve_mode, 1},
    {ReqLLM.Provider.Options.Namespace, :classify_entries, 2},
    {ReqLLM.Provider.Options.Namespace, :provider_schema_keys, 1},
    {ReqLLM.Provider.Options.Namespace, :known_provider_ids, 1}
  ]

  def run do
    Application.load(:req_llm)
    Application.ensure_all_started(:telemetry)
    ReqLLM.Providers.initialize()

    IO.puts(
      "provider scenario route context messages namespaces defaults google_mode layers schemas registries body_sha256"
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
        [_, _, 1, 1, _, 0, 0, 0] = counts
        IO.puts(Enum.join([provider, scenario, route] ++ counts ++ [hash], " "))
      end
    end
  end

  def check_options do
    Application.put_env(:req_llm, :load_dotenv, false)
    {:ok, _} = Application.ensure_all_started(:req_llm)

    IO.puts(
      "provider scenario mode context messages namespaces defaults google_mode layers schemas registries"
    )

    for {provider, id, values} <- [
          {:openai, "gpt-4o-mini", [openai_stream_transport: :sse]},
          {:groq, "llama-3.3-70b-versatile", [service_tier: "auto"]},
          {:openrouter, "openai/gpt-4o-mini", [app_title: "test"]},
          {:xai, "grok-3", [xai_api: :chat]},
          {:github_copilot, "gpt-4o", [github_copilot_auth: :token]}
        ],
        {shape, options} <- [
          keyword: values,
          map: Map.new(values, fn {key, value} -> {Atom.to_string(key), value} end),
          scoped: [{provider, values}]
        ] do
      model =
        LLMDB.Model.new!(%{
          id: id,
          provider: provider,
          extra: %{wire: %{protocol: "openai_chat"}}
        })

      check_text(model, shape, options, 1)
    end

    for {provider, id} <- [
          openai: "gpt-4o-mini",
          anthropic: "claude-sonnet-4-5",
          google: "gemini-2.5-flash",
          groq: "llama-3.3-70b-versatile",
          amazon_bedrock: "us.anthropic.claude-sonnet-4-5-20250929-v1:0",
          azure: "gpt-4o-mini",
          openrouter: "openai/gpt-4o-mini",
          xai: "grok-3",
          github_copilot: "gpt-4o"
        ] do
      model = LLMDB.Model.new!(%{id: id, provider: provider})
      extra = if provider == :azure, do: [deployment: "test"], else: []
      opts = [provider_options: [{provider, extra}]]
      {counts, _} = measure(model, "input", opts, :object)
      check_counts(provider, :object, :buffered, counts, 1)
    end

    for {module, id, values} <- [
          {ReqLLM.Providers.OpenAI, "gpt-4o-mini", [openai_stream_transport: :sse]},
          {ReqLLM.Providers.Anthropic, "claude-sonnet-4-5", [anthropic_top_k: 17]}
        ] do
      provider = module.provider_id()
      model = LLMDB.Model.new!(%{id: id, provider: provider})
      opts = [api_key: "test", provider_options: [{provider, values}]]

      {counts, {:ok, _request}} =
        trace(fn -> module.prepare_request(:chat, model, "input", opts) end)

      check_counts(provider, :scoped, :provider, counts, 1)
    end

    Application.put_env(:req_llm, :openai,
      provider_options: [openai_json_schema_strict: false, openai_stream_transport: :websocket]
    )

    model =
      LLMDB.Model.new!(%{
        id: "gpt-4o-mini",
        provider: :openai,
        extra: %{
          wire: %{protocol: "openai_chat"},
          provider_options: [openai_json_schema_strict: true]
        }
      })

    check_text(model, :layered, [openai: [openai_stream_transport: :sse]], 3)
  end

  defp check_text(model, shape, values, layers) do
    opts = [provider_options: values]
    {counts, _} = measure(model, "input", opts)
    check_counts(model.provider, shape, :buffered, counts, layers)
    {counts, _} = trace(fn -> stream(model, opts) end)
    check_counts(model.provider, shape, :stream, counts, layers)
  end

  defp check_counts(provider, shape, mode, counts, layers) do
    IO.puts(Enum.join([provider, shape, mode] ++ counts, " "))
    [_, _, 1, 1, _, ^layers, 1, 1] = counts
  end

  defp stream(model, extra) do
    frames = [
      ~s(data: {"choices":[{"index":0,"delta":{"content":"ok"}}]}\n\n),
      ~s(data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n),
      "data: [DONE]\n\n"
    ]

    opts = request_options(Test.stream(frames)) ++ extra
    {:ok, response} = ReqLLM.stream_text(model, "input", opts)
    "ok" = ReqLLM.StreamResponse.text(response)
  end

  defp request_options(adapter) do
    [api_key: "test", base_url: "http://127.0.0.1:1", http_options: [adapter: adapter]]
  end

  defp measure(model, messages, extra, operation \\ :chat) do
    stop = fn req -> throw({:prepared, IO.iodata_to_binary(req.body)}) end
    opts = request_options(stop) ++ extra
    trace(fn -> prepare(operation, model, messages, opts) end)
  end

  defp prepare(operation, model, messages, opts) do
    result =
      case operation do
        :chat -> ReqLLM.generate_text(model, messages, opts)
        :object -> ReqLLM.generate_object(model, messages, [name: [type: :string]], opts)
      end

    raise "Request did not reach the local adapter: #{inspect(result, limit: 10)}"
  catch
    {:prepared, body} -> Base.encode16(:crypto.hash(:sha256, body), case: :lower)
  end

  defp trace(run) do
    for {module, _, _} = call <- @calls do
      Code.ensure_loaded!(module)
      1 = :erlang.trace_pattern(call, true, [:call_count])
    end

    result = run.()

    counts =
      for call <- @calls do
        {:call_count, count} = :erlang.trace_info(call, :call_count)
        count
      end

    {counts, result}
  after
    for call <- @calls, do: :erlang.trace_pattern(call, false, [:call_count])
  end
end

ReqLLM.RequestWork.run()
if "--options" in System.argv(), do: ReqLLM.RequestWork.check_options()

defmodule ReqLLM.PlanSideEffectsTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  if not (Code.ensure_loaded?(:trace) and function_exported?(:trace, :session_create, 3)) do
    @moduletag skip: "requires OTP 27+ trace sessions"
  end

  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Test.HTTPAdapter

  @sentinel "plan-side-effect-sentinel-7731"
  @config_sentinel "plan-config-credential-4410"
  @observe_timeout 10_000

  @credential_keys [
    :api_key,
    :access_token,
    :auth_file,
    :oauth_file,
    :oauth_http_options,
    :chatgpt_account_id,
    :auth_mode
  ]
  @credential_key_names @credential_keys ++ Enum.map(@credential_keys, &Atom.to_string/1)

  @key_guard (for key <- @credential_key_names, position <- [:"$1", :"$2"] do
                {:"=:=", position, key}
              end)
             |> Enum.reduce(fn clause, acc -> {:orelse, acc, clause} end)
             |> then(&{:orelse, &1, {:is_list, :"$2"}})

  @key_access_patterns [
    {Keyword, :get, :_},
    {Keyword, :fetch, :_},
    {Keyword, :fetch!, :_},
    {Keyword, :has_key?, :_},
    {Keyword, :pop, :_},
    {Keyword, :pop!, :_},
    {Keyword, :take, :_},
    {Keyword, :split, :_},
    {Map, :get, :_},
    {Map, :fetch, :_},
    {Map, :fetch!, :_},
    {Map, :has_key?, :_},
    {Map, :pop, :_},
    {Map, :take, :_},
    {Map, :split, :_},
    {Access, :get, :_},
    {Access, :fetch, :_},
    {:maps, :get, :_},
    {:maps, :find, :_},
    {:proplists, :get_value, :_}
  ]

  @categories %{
    env: [
      {System, :get_env, :_},
      {System, :fetch_env, :_},
      {System, :fetch_env!, :_},
      {:os, :getenv, :_}
    ],
    config: [
      {Application, :get_env, :_},
      {Application, :fetch_env, :_},
      {Application, :fetch_env!, :_},
      {Application, :get_all_env, :_},
      {:application, :get_env, :_},
      {:application, :get_all_env, :_}
    ],
    credentials: [
      {ReqLLM.Keys, :_, :_},
      {ReqLLM.Auth, :_, :_},
      {ReqLLM.OAuth, :_, :_},
      {ReqLLM.Providers.Anthropic.OAuth, :_, :_},
      {ReqLLM.Providers.OpenAI.OAuth, :_, :_},
      {ReqLLM.Providers.Anthropic, :refresh_oauth_credentials, :_}
    ],
    files: [
      {File, :_, :_},
      {:file, :_, :_},
      {:filelib, :_, :_},
      {:prim_file, :_, :_},
      {Path, :wildcard, :_}
    ],
    fixtures: [
      {ReqLLM.Step.Fixture, :_, :_},
      {ReqLLM.Step.Fixture.Backend, :_, :_},
      {ReqLLM.Streaming.Fixtures, :_, :_},
      {ReqLLM.Test.Fixtures, :_, :_},
      {ReqLLM.Test.VCR, :_, :_}
    ],
    transport: [
      {Finch, :request, :_},
      {Finch, :stream, :_},
      {Finch, :stream_while, :_},
      {Finch, :async_request, :_},
      {Req, :request, :_},
      {Req, :request!, :_},
      {Req, :run, :_},
      {Req, :run!, :_},
      {Req.Request, :run_request, :_},
      {Req.Steps, :run_finch, :_},
      {Mint.HTTP, :connect, :_},
      {:gen_tcp, :connect, :_},
      {:ssl, :connect, :_},
      {ReqLLM.Transport, :_, :_},
      {ReqLLM.Streaming, :_, :_},
      {ReqLLM.StreamServer, :_, :_},
      {ReqLLM.Streaming.FinchClient, :_, :_},
      {ReqLLM.Streaming.WebSocketClient, :_, :_},
      {ReqLLM.Streaming.WebSocketSession, :_, :_},
      {ReqLLM.Streaming.InProcessClient, :_, :_},
      {ReqLLM.Providers.OpenAI.WebSocket, :_, :_},
      {WebSockex, :_, :_},
      {Mint.WebSocket, :_, :_}
    ],
    telemetry: [
      {:telemetry, :execute, :_},
      {:telemetry, :span, :_},
      {ReqLLM.Telemetry, :_, :_},
      {ReqLLM.OpenTelemetry, :_, :_}
    ]
  }

  @effect_categories [
    :credentials,
    :config_credential,
    :files,
    :fixtures,
    :transport,
    :telemetry
  ]

  @chat_wire %{provider: :openai, id: "chat-latest", extra: %{wire: %{protocol: "openai_chat"}}}

  setup_all do
    for {app, _description, _version} <- Application.loaded_applications(),
        module <- Application.spec(app, :modules) || [],
        do: Code.ensure_loaded(module)

    :ok
  end

  setup do
    env_before = System.get_env()
    config_before = Application.get_all_env(:req_llm)

    System.put_env("OPENAI_API_KEY", @sentinel)
    System.put_env("ANTHROPIC_API_KEY", @sentinel)
    Application.put_env(:req_llm, :openai_api_key, @sentinel)
    Application.put_env(:req_llm, :anthropic_api_key, @sentinel)
    Application.put_env(:req_llm, :openai, provider_credentials())
    Application.put_env(:req_llm, :anthropic, provider_credentials())

    on_exit(fn -> restore(env_before, config_before) end)
    :ok
  end

  describe "observer controls" do
    test "each category of effect is detected when the real function is called" do
      config = Application.get_env(:req_llm, :openai)

      obs =
        observe(fn ->
          System.get_env("PLAN_CONTROL")
          Application.get_env(:req_llm, :plan_control)
          Keyword.get(config, :api_key)
          ReqLLM.Keys.get(:openai, [])
          File.read("/nonexistent/plan-control")

          try do
            ReqLLM.Test.Fixtures.replay_path("openai:gpt-4o-mini", fixture: "plan-control")
          rescue
            RuntimeError -> :missing_fixture
          end

          :telemetry.execute([:plan_control], %{}, %{})

          Req.new(url: "http://plan-control.invalid")
          |> HTTPAdapter.attach(fn request -> {request, Req.Response.new(status: 200)} end)
          |> Req.request()

          :ok
        end)

      by_category = Enum.group_by(obs.calls, &category/1)
      detected = [:env, :config, :config_credential | @effect_categories] |> Enum.uniq()

      for category <- detected do
        assert by_category[category] not in [nil, []], "no #{category} call was observed"
      end

      assert {System, :get_env, ["PLAN_CONTROL"]} in obs.calls
      assert {:telemetry, :execute, [[:plan_control], %{}, %{}]} in obs.calls
    end

    test "file existence, metadata, listing, and write probes are detected" do
      probes = [
        {"File.exists?", fn -> File.exists?("/nonexistent/plan-control") end},
        {"File.regular?", fn -> File.regular?("/nonexistent/plan-control") end},
        {"File.dir?", fn -> File.dir?("/nonexistent/plan-control") end},
        {"File.stat", fn -> File.stat("/nonexistent/plan-control") end},
        {"File.ls", fn -> File.ls("/nonexistent/plan-control") end},
        {"File.read", fn -> File.read("/nonexistent/plan-control") end},
        {"File.write", fn -> File.write("/nonexistent/plan-control/x", "") end},
        {":file.read_file_info", fn -> :file.read_file_info(~c"/nonexistent/plan-control") end},
        {":file.list_dir", fn -> :file.list_dir(~c"/nonexistent/plan-control") end},
        {":filelib.is_file", fn -> :filelib.is_file(~c"/nonexistent/plan-control") end},
        {"Path.wildcard", fn -> Path.wildcard("/nonexistent/plan-control/*") end}
      ]

      for {label, probe} <- probes do
        obs = observe(probe)
        assert Enum.any?(obs.calls, &(category(&1) == :files)), "#{label} was not detected"
      end
    end

    test "reads of a credential key inside the loaded provider config are detected" do
      config = Application.get_env(:req_llm, :openai)
      map_config = Map.new(config)

      probes = [
        {"Keyword.get", fn -> Keyword.get(config, :api_key) end},
        {"Keyword.get/3", fn -> Keyword.get(config, :access_token, nil) end},
        {"Keyword.fetch", fn -> Keyword.fetch(config, :auth_file) end},
        {"Keyword.take", fn -> Keyword.take(config, [:api_key, :base_url]) end},
        {"Access.get", fn -> config[:api_key] end},
        {"Map.get with a string key", fn -> Map.get(map_config, "api_key") end},
        {"Map.fetch", fn -> Map.fetch(map_config, :oauth_file) end}
      ]

      for {label, probe} <- probes do
        obs = observe(probe)
        assert Enum.any?(obs.calls, &(category(&1) == :config_credential)), "#{label} missed"
      end
    end

    test "non-credential reads of the provider config and reads of other containers are not flagged" do
      config = Application.get_env(:req_llm, :openai)
      other = [api_key: "not the config", base_url: "https://other.test"]

      obs =
        observe(fn ->
          Keyword.get(config, :provider_options)
          Keyword.get(config, :base_url, nil)
          Keyword.get(other, :api_key)
          config[:unrelated]
        end)

      assert Enum.filter(obs.calls, &(category(&1) == :config_credential)) == []
    end

    test "the defaults helper reads no credential key, and a direct read after it is flagged" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")

      obs =
        observe(fn ->
          config = Application.get_env(:req_llm, :openai)
          _ = ReqLLM.Provider.Options.Defaults.merge(ReqLLM.Providers.OpenAI, :chat, model, [])
          Keyword.get(config, :api_key)
        end)

      assert [{Keyword, :get, [_config, :api_key]}] =
               Enum.filter(obs.calls, &(category(&1) == :config_credential))
    end

    test "a cross-provider config read is outside the case's allowed reads" do
      obs = observe(fn -> Application.get_env(:req_llm, :anthropic, []) end)

      assert config_reads(obs) -- allowed_config_reads("openai:gpt-4o-mini") ==
               [{:req_llm, :anthropic}]

      assert config_reads(obs) -- allowed_config_reads("anthropic:claude-sonnet-4-5") == []
    end

    test "spawned processes are observed" do
      obs =
        observe(fn -> Task.async(fn -> System.get_env("PLAN_CONTROL") end) |> Task.await() end)

      assert obs.spawns >= 1
      assert {System, :get_env, ["PLAN_CONTROL"]} in obs.calls
    end

    test "every category has at least one installed trace pattern" do
      obs = observe(fn -> :ok end)

      for {category, count} <- obs.installed, do: assert(count > 0, "#{category} is untraced")

      assert Map.keys(obs.installed) |> Enum.sort() ==
               [:config_credential | Map.keys(@categories)] |> Enum.sort()
    end

    test "execution trips the same traps that plan/3 must not" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")

      keyless =
        observe(fn ->
          Anthropic.prepare_request(:chat, model, "Hello", fixture: "plan-control")
        end)

      parent = self()

      http =
        HTTPAdapter.options(fn request ->
          send(parent, {:sent, request.url.path})
          {request, Req.Response.new(status: 500, body: "boom")}
        end)

      sent =
        observe(fn ->
          ReqLLM.generate_text(model, "Hello",
            api_key: "k",
            max_retries: 0,
            req_http_options: http
          )
        end)

      assert_received {:sent, "/v1/messages"}

      keyless_categories = keyless.calls |> Enum.map(&category/1) |> Enum.uniq()
      sent_categories = sent.calls |> Enum.map(&category/1) |> Enum.uniq()

      assert Enum.any?(keyless.calls, &match?({ReqLLM.Auth, :resolve!, _}, &1))
      assert :credentials in keyless_categories
      assert :fixtures in keyless_categories
      assert :transport in sent_categories
      assert :telemetry in sent_categories
    end
  end

  describe "observer cleanup" do
    test "a timeout kills the worker and destroys the trace session" do
      obs = run_observed(fn -> Process.sleep(:infinity) end, timeout: 100)

      assert obs.status == :timeout
      refute Process.alive?(obs.worker)
      assert_session_destroyed(obs.session)
      refute_received {:trace, _pid, _event, _data}
      refute_received {:trace, _pid, _event, _data, _extra}
    end

    test "a crash in the observed function is reported without waiting for the timeout" do
      started = System.monotonic_time(:millisecond)
      obs = run_observed(fn -> raise "plan observer crash control" end)

      assert obs.status == :crashed
      assert System.monotonic_time(:millisecond) - started < 2_000
      refute Process.alive?(obs.worker)
      assert_session_destroyed(obs.session)
    end

    test "a killed worker is reported and cleaned up" do
      obs = run_observed(fn -> Process.exit(self(), :kill) end)

      assert obs.status == :down
      assert_session_destroyed(obs.session)
    end

    test "a successful run destroys its session and leaves no trace messages behind" do
      obs = run_observed(fn -> Task.async(fn -> System.get_env("X") end) |> Task.await() end)

      assert obs.status == :ok
      refute Process.alive?(obs.worker)
      assert_session_destroyed(obs.session)
      refute_received {:trace, _pid, _event, _data}
      refute_received {:trace, _pid, _event, _data, _extra}
      refute_received {:trace_delivered, _tracee, _ref}
    end

    test "a trace pattern that existed before the observation survives it" do
      probe = {__MODULE__, :preexisting_probe, 0}
      match_spec = [{:_, [], [{:message, :preexisting}]}]
      assert :erlang.trace_pattern(probe, match_spec, [:global]) == 1
      on_exit(fn -> :erlang.trace_pattern(probe, false, [:global]) end)

      before = {
        :erlang.trace_info(probe, :traced),
        :erlang.trace_info(probe, :match_spec)
      }

      assert before == {{:traced, :global}, {:match_spec, match_spec}}

      obs =
        observe(fn -> __MODULE__.preexisting_probe() end, extra_patterns: [probe])

      assert {__MODULE__, :preexisting_probe, []} in obs.calls

      assert {
               :erlang.trace_info(probe, :traced),
               :erlang.trace_info(probe, :match_spec)
             } == before
    end

    test "observations leave the global trace state of the probed functions unchanged" do
      functions = [{System, :get_env, 1}, {Keyword, :get, 2}]

      state = fn ->
        Map.new(functions, fn function ->
          {function,
           {:erlang.trace_info(function, :traced), :erlang.trace_info(function, :match_spec)}}
        end)
      end

      before = state.()
      obs = observe(fn -> System.get_env("X") end)

      assert obs.installed.env > 0
      assert state.() == before
    end

    test "a global trace pattern that exists before the observation is not removed or replaced" do
      match_spec = [{:_, [], [{:message, :preexisting}]}]

      for function <- [{System, :get_env, 1}, {Keyword, :get, 2}] do
        assert :erlang.trace_pattern(function, match_spec, [:global]) == 1
        on_exit(fn -> :erlang.trace_pattern(function, false, [:global]) end)
      end

      before = %{
        env:
          {:erlang.trace_info({System, :get_env, 1}, :traced),
           :erlang.trace_info({System, :get_env, 1}, :match_spec)},
        keyword:
          {:erlang.trace_info({Keyword, :get, 2}, :traced),
           :erlang.trace_info({Keyword, :get, 2}, :match_spec)}
      }

      assert {{:traced, :global}, {:match_spec, ^match_spec}} = before.env
      assert {{:traced, :global}, {:match_spec, ^match_spec}} = before.keyword

      obs = observe(fn -> System.get_env("X") end)

      assert {System, :get_env, ["X"]} in obs.calls

      assert %{
               env:
                 {:erlang.trace_info({System, :get_env, 1}, :traced),
                  :erlang.trace_info({System, :get_env, 1}, :match_spec)},
               keyword:
                 {:erlang.trace_info({Keyword, :get, 2}, :traced),
                  :erlang.trace_info({Keyword, :get, 2}, :match_spec)}
             } == before
    end
  end

  describe "plan/3 side effects" do
    test "makes no credential, file, fixture, transport, or telemetry call and spawns nothing" do
      for {label, model, operation, opts, expected} <- plan_cases() do
        obs = observe(fn -> ReqLLM.plan(model, operation, opts) end)

        assert match?({^expected, _}, obs.result), "#{label}: #{inspect(obs.result)}"

        for category <- @effect_categories do
          assert Enum.filter(obs.calls, &(category(&1) == category)) == [],
                 "#{label}: unexpected #{category} calls"
        end

        assert Enum.filter(obs.calls, &(category(&1) == :env)) == [], "#{label}: read env"
        assert obs.spawns == 0, "#{label}: spawned a process"
        refute inspect(obs.result) =~ @sentinel, "#{label}: leaked a credential"
        refute inspect(obs.result) =~ @config_sentinel, "#{label}: leaked a config credential"
      end
    end

    test "reads only the catalog registry and its own provider's app config entry" do
      for {label, model, operation, opts, _expected} <- plan_cases() do
        obs = observe(fn -> ReqLLM.plan(model, operation, opts) end)
        reads = config_reads(obs)

        assert reads -- allowed_config_reads(model) == [], "#{label}: read #{inspect(reads)}"
        refute {:req_llm, :openai_api_key} in reads
        refute {:req_llm, :anthropic_api_key} in reads
      end
    end

    test "reads the provider's app config entry for provider_options defaults only" do
      Application.put_env(:req_llm, :anthropic,
        api_key: @config_sentinel,
        base_url: @config_sentinel,
        provider_options: [anthropic_top_k: 5]
      )

      obs =
        observe(fn -> ReqLLM.plan("anthropic:claude-sonnet-4-5-20250929", :chat, []) end)

      assert {:ok, diagnostic} = obs.result

      assert diagnostic.options == %{
               canonical: [:anthropic_top_k],
               translated: [:anthropic_top_k]
             }

      refute inspect(diagnostic) =~ @config_sentinel
      assert {:req_llm, :anthropic} in config_reads(obs)
      assert Enum.filter(obs.calls, &(category(&1) in [:env, :credentials])) == []
      assert Enum.filter(obs.calls, &(category(&1) == :config_credential)) == []
    end

    test "leaves the process environment and application config unchanged" do
      env_before = System.get_env()
      config_before = Application.get_all_env(:req_llm)

      for {_label, model, operation, opts, _expected} <- plan_cases() do
        ReqLLM.plan(model, operation, opts)
      end

      assert System.get_env() == env_before
      assert Application.get_all_env(:req_llm) == config_before
    end
  end

  def preexisting_probe, do: :ok

  defp provider_credentials do
    [
      api_key: @config_sentinel,
      access_token: @config_sentinel,
      auth_file: @config_sentinel,
      oauth_file: @config_sentinel
    ]
  end

  defp allowed_config_reads(model),
    do: [{:llm_db, :provider_registry}, {:req_llm, provider_of(model)}]

  defp provider_of(%{provider: provider}), do: provider

  defp provider_of(spec) when is_binary(spec),
    do: spec |> String.split(":", parts: 2) |> hd() |> String.to_existing_atom()

  defp config_reads(obs) do
    obs.calls
    |> Enum.filter(&(category(&1) == :config))
    |> Enum.map(fn {_module, _function, args} -> args |> Enum.take(2) |> List.to_tuple() end)
    |> Enum.uniq()
  end

  defp assert_session_destroyed(session) do
    assert_raise ArgumentError, fn ->
      :trace.function(session, {System, :get_env, :_}, [], [:global])
    end
  end

  defp plan_cases do
    callback = fn request -> request end

    catalog_only =
      LLMDB.Model.new!(%{provider: :openai, id: "catalog-only-model", catalog_only: true})

    disabled =
      LLMDB.Model.new!(%{
        provider: :openai,
        id: "disabled-text-model",
        extra: %{wire: %{protocol: "openai_responses"}},
        execution: %{text: %{supported: false}}
      })

    gateway_only = %{
      provider: :perplexity,
      id: "gateway-model",
      execution: %{
        text: %{
          supported: true,
          family: "openai_chat_compatible",
          wire_protocol: "openai_chat",
          path: "/chat/completions"
        }
      }
    }

    [
      {"buffered OpenAI Responses", "openai:gpt-4o-mini", :chat, [], :ok},
      {"streamed OpenAI Responses", "openai:gpt-4o-mini", :chat, [stream: true], :ok},
      {"streamed OpenAI Responses over WebSocket", "openai:gpt-4o-mini", :chat,
       [stream: true, provider_options: [openai_stream_transport: :websocket]], :ok},
      {"buffered OpenAI Chat with translation warnings", @chat_wire, :chat,
       [max_tokens: 64, temperature: 0.2], :ok},
      {"inferred OpenAI Chat", %{provider: :openai, id: "unregistered-chat-model"}, :chat, [],
       :ok},
      {"inferred OpenAI Responses", %{provider: :openai, id: "gpt-5-unregistered"}, :object, [],
       :ok},
      {"buffered Anthropic object", "anthropic:claude-sonnet-4-5-20250929", :object, [], :ok},
      {"streamed Anthropic", "anthropic:claude-sonnet-4-5-20250929", :chat, [stream: true], :ok},
      {"credential, fixture, and callback options", "anthropic:claude-sonnet-4-5-20250929", :chat,
       [
         api_key: @sentinel,
         access_token: @sentinel,
         auth_mode: :oauth,
         oauth_file: "/nonexistent/plan-oauth.json",
         auth_file: "/nonexistent/plan-auth.json",
         fixture: "plan-fixture",
         on_finch_request: callback,
         req_http_options: [headers: [{"x-secret", @sentinel}]]
       ], :ok},
      {"unsupported WebSocket on Anthropic", "anthropic:claude-sonnet-4-5-20250929", :chat,
       [stream: true, provider_options: [openai_stream_transport: :websocket]], :error},
      {"unsupported WebSocket on OpenAI Chat", @chat_wire, :chat,
       [stream: true, provider_options: [openai_stream_transport: :websocket]], :error},
      {"on_unsupported: :error", @chat_wire, :chat,
       [max_tokens: 64, temperature: 0.2, on_unsupported: :error], :error},
      {"catalog-only model", catalog_only, :chat, [api_key: @sentinel], :error},
      {"disabled operation", disabled, :chat, [api_key: @sentinel], :error},
      {"invalid wire protocol",
       %{provider: :openai, id: "bad-wire", extra: %{wire: %{protocol: @sentinel}}}, :chat, [],
       :error},
      {"non-boolean stream", "openai:gpt-4o-mini", :chat, [stream: @sentinel], :error},
      {"invalid option container", "openai:gpt-4o-mini", :chat, [{"secret", @sentinel}], :error},
      {"gateway-only provider", gateway_only, :chat, [api_key: @sentinel], :error}
    ]
  end

  defp observe(fun, opts \\ []) do
    case run_observed(fun, opts) do
      %{status: :ok} = obs ->
        obs

      %{status: status, detail: detail} ->
        flunk("observed function #{status}: #{inspect(detail)}")
    end
  end

  defp run_observed(fun, opts \\ []) do
    parent = self()
    timeout = Keyword.get(opts, :timeout, @observe_timeout)
    extra_patterns = Keyword.get(opts, :extra_patterns, [])

    session = :trace.session_create(:plan_side_effects, parent, [])
    on_exit(fn -> :trace.session_destroy(session) end)

    {worker, monitor} = spawn_worker(parent, fun)
    on_exit(fn -> Process.exit(worker, :kill) end)

    try do
      installed = install_patterns(session, extra_patterns)
      1 = :trace.process(session, worker, true, [:call, :procs, :set_on_spawn])
      send(worker, :run)

      case await_worker(worker, monitor, timeout) do
        {:ok, result} ->
          {calls, spawns} = collect_trace(session)

          observation(:ok, worker, session, installed,
            result: result,
            calls: calls,
            spawns: spawns
          )

        {status, detail} ->
          observation(status, worker, session, installed, detail: detail)
      end
    after
      Process.exit(worker, :kill)
      :trace.session_destroy(session)
      flush_trace_messages()
    end
  end

  defp observation(status, worker, session, installed, fields) do
    Map.merge(
      %{
        status: status,
        worker: worker,
        session: session,
        installed: installed,
        result: nil,
        detail: nil,
        calls: [],
        spawns: 0
      },
      Map.new(fields)
    )
  end

  defp spawn_worker(parent, fun) do
    spawn_monitor(fn ->
      receive do
        :run ->
          reply =
            try do
              {:ok, fun.()}
            catch
              kind, reason -> {:crashed, {kind, reason}}
            end

          send(parent, {:finished, self(), reply})

          receive do
            :stop -> :ok
          end
      end
    end)
  end

  defp await_worker(worker, monitor, timeout) do
    receive do
      {:finished, ^worker, {:ok, result}} -> {:ok, result}
      {:finished, ^worker, {:crashed, detail}} -> {:crashed, detail}
      {:DOWN, ^monitor, :process, ^worker, reason} -> {:down, reason}
    after
      timeout -> {:timeout, timeout}
    end
  end

  defp install_patterns(session, extra_patterns) do
    categories =
      if extra_patterns == [], do: @categories, else: Map.put(@categories, :probe, extra_patterns)

    installed =
      Map.new(categories, fn {category, patterns} ->
        {category, install(session, patterns, [{:_, [], []}])}
      end)

    key_access =
      install(session, @key_access_patterns, [
        {[:"$1", :"$2"], [@key_guard], []},
        {[:"$1", :"$2", :_], [@key_guard], []}
      ])

    Map.put(installed, :config_credential, key_access)
  end

  defp install(session, patterns, match_spec) do
    Enum.count(patterns, fn {module, _function, _arity} = pattern ->
      Code.ensure_loaded?(module) and
        :trace.function(session, pattern, match_spec, [:global]) > 0
    end)
  end

  defp collect_trace(session) do
    ref = :trace.delivered(session, :all)
    collect(ref, [], 0)
  end

  defp collect(ref, calls, spawns) do
    receive do
      {:trace, _pid, :call, call} -> collect(ref, [call | calls], spawns)
      {:trace, _pid, :spawn, _child, _mfa} -> collect(ref, calls, spawns + 1)
      {:trace, _pid, _event, _data} -> collect(ref, calls, spawns)
      {:trace, _pid, _event, _data, _extra} -> collect(ref, calls, spawns)
      {:trace_delivered, :all, ^ref} -> {Enum.reverse(calls), spawns}
    end
  end

  defp flush_trace_messages do
    receive do
      {:trace, _pid, _event, _data} -> flush_trace_messages()
      {:trace, _pid, _event, _data, _extra} -> flush_trace_messages()
      {:trace_delivered, _tracee, _ref} -> flush_trace_messages()
    after
      0 -> :ok
    end
  end

  defp category({module, function, _args} = call) do
    if {module, function, :_} in @key_access_patterns do
      if credential_read?(call), do: :config_credential
    else
      Enum.find_value(@categories, fn {category, patterns} ->
        if Enum.any?(patterns, &pattern_match?(&1, module, function)), do: category
      end)
    end
  end

  defp pattern_match?({module, :_, :_}, module, _function), do: true
  defp pattern_match?({module, function, :_}, module, function), do: true
  defp pattern_match?(_pattern, _module, _function), do: false

  defp credential_read?({_module, _function, args}) do
    Enum.any?(args, &holds_config_sentinel?/1) and Enum.any?(args, &names_credential_key?/1)
  end

  defp holds_config_sentinel?(arg) when is_list(arg) or is_map(arg),
    do: inspect(arg, limit: :infinity, printable_limit: :infinity) =~ @config_sentinel

  defp holds_config_sentinel?(_arg), do: false

  defp names_credential_key?(arg) when is_list(arg),
    do: Enum.any?(arg, &(&1 in @credential_key_names))

  defp names_credential_key?(arg), do: arg in @credential_key_names

  defp restore(env_before, config_before) do
    for {key, _value} <- System.get_env(),
        not Map.has_key?(env_before, key),
        do: System.delete_env(key)

    System.put_env(env_before)

    for {key, _value} <- Application.get_all_env(:req_llm),
        not Keyword.has_key?(config_before, key),
        do: Application.delete_env(:req_llm, key)

    for {key, value} <- config_before, do: Application.put_env(:req_llm, key, value)
  end
end

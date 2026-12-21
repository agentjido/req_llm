defmodule ReqLLM.PlanSideEffectsTest do
  use ExUnit.Case, async: false

  @moduletag contract: :public_api

  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Test.HTTPAdapter

  @sentinel "plan-side-effect-sentinel-7731"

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
      {File, :read, :_},
      {File, :read!, :_},
      {File, :open, :_},
      {File, :open!, :_},
      {File, :stream!, :_},
      {:file, :read_file, :_},
      {:file, :open, :_},
      {:file, :consult, :_}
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

  @effect_categories [:credentials, :files, :fixtures, :transport, :telemetry]

  @allowed_config_reads [
    {:llm_db, :provider_registry},
    {:req_llm, :openai},
    {:req_llm, :anthropic}
  ]

  @chat_wire %{provider: :openai, id: "chat-latest", extra: %{wire: %{protocol: "openai_chat"}}}

  setup do
    env_before = System.get_env()
    config_before = Application.get_all_env(:req_llm)

    System.put_env("OPENAI_API_KEY", @sentinel)
    System.put_env("ANTHROPIC_API_KEY", @sentinel)
    Application.put_env(:req_llm, :openai_api_key, @sentinel)
    Application.put_env(:req_llm, :anthropic_api_key, @sentinel)

    on_exit(fn -> restore(env_before, config_before) end)
    :ok
  end

  describe "observer controls" do
    test "each category of effect is detected when the real function is called" do
      obs =
        observe(fn ->
          System.get_env("PLAN_CONTROL")
          Application.get_env(:req_llm, :plan_control)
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

      for category <- [:env, :config, :credentials, :files, :fixtures, :transport, :telemetry] do
        assert by_category[category] not in [nil, []], "no #{category} call was observed"
      end

      assert {System, :get_env, ["PLAN_CONTROL"]} in obs.calls
      assert {:telemetry, :execute, [[:plan_control], %{}, %{}]} in obs.calls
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
      assert Map.keys(obs.installed) |> Enum.sort() == Map.keys(@categories) |> Enum.sort()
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
      end
    end

    test "reads only the catalog registry and the provider's own app config entry" do
      for {label, model, operation, opts, _expected} <- plan_cases() do
        reads =
          observe(fn -> ReqLLM.plan(model, operation, opts) end).calls
          |> Enum.filter(&(category(&1) == :config))
          |> Enum.map(fn {_module, _function, args} ->
            args |> Enum.take(2) |> List.to_tuple()
          end)
          |> Enum.uniq()

        assert reads -- @allowed_config_reads == [], "#{label}: read #{inspect(reads)}"
        refute {:req_llm, :openai_api_key} in reads
        refute {:req_llm, :anthropic_api_key} in reads
      end
    end

    test "reads the provider's app config entry for provider_options defaults only" do
      Application.put_env(:req_llm, :anthropic,
        api_key: @sentinel,
        base_url: @sentinel,
        provider_options: [anthropic_top_k: 5]
      )

      obs =
        observe(fn -> ReqLLM.plan("anthropic:claude-sonnet-4-5-20250929", :chat, []) end)

      assert {:ok, diagnostic} = obs.result

      assert diagnostic.options == %{
               canonical: [:anthropic_top_k],
               translated: [:anthropic_top_k]
             }

      refute inspect(diagnostic) =~ @sentinel

      assert Enum.filter(obs.calls, &(category(&1) == :config))
             |> Enum.any?(fn {_module, _function, args} ->
               Enum.take(args, 2) == [:req_llm, :anthropic]
             end)

      assert Enum.filter(obs.calls, &(category(&1) in [:env, :credentials])) == []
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

  defp observe(fun) do
    parent = self()

    installed =
      Map.new(@categories, fn {category, patterns} ->
        count =
          Enum.count(patterns, fn {module, _function, _arity} = pattern ->
            Code.ensure_loaded?(module) and
              :erlang.trace_pattern(pattern, [{:_, [], []}], [:global]) > 0
          end)

        {category, count}
      end)

    worker =
      spawn(fn ->
        receive do
          :run ->
            send(parent, {:finished, self(), fun.()})

            receive do
              :stop -> :ok
            end
        end
      end)

    :erlang.trace(worker, true, [:call, :procs, :set_on_spawn, {:tracer, parent}])
    send(worker, :run)

    result =
      receive do
        {:finished, ^worker, result} -> result
      after
        10_000 -> flunk("observed function did not finish")
      end

    ref = :erlang.trace_delivered(worker)
    {calls, spawns} = collect(ref, [], 0)
    :erlang.trace(worker, false, [:call, :procs, :set_on_spawn])
    send(worker, :stop)

    for {_category, patterns} <- @categories, pattern <- patterns do
      if Code.ensure_loaded?(elem(pattern, 0)),
        do: :erlang.trace_pattern(pattern, false, [:global])
    end

    %{result: result, calls: calls, spawns: spawns, installed: installed}
  end

  defp collect(ref, calls, spawns) do
    receive do
      {:trace, _pid, :call, call} -> collect(ref, [call | calls], spawns)
      {:trace, _pid, :spawn, _child, _mfa} -> collect(ref, calls, spawns + 1)
      {:trace, _pid, _event, _data} -> collect(ref, calls, spawns)
      {:trace, _pid, _event, _data, _extra} -> collect(ref, calls, spawns)
      {:trace_delivered, _pid, ^ref} -> {Enum.reverse(calls), spawns}
    end
  end

  defp category({module, function, _args}) do
    Enum.find_value(@categories, fn {category, patterns} ->
      if Enum.any?(patterns, &pattern_match?(&1, module, function)), do: category
    end)
  end

  defp pattern_match?({module, :_, :_}, module, _function), do: true
  defp pattern_match?({module, function, :_}, module, function), do: true
  defp pattern_match?(_pattern, _module, _function), do: false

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

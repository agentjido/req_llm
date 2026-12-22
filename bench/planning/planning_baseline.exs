defmodule ReqLLM.Bench.PlanningBaseline do
  @moduledoc """
  Offline planning baseline for the M1 request planning refactor (agentjido/req_llm#1365).

  Run it through `bench/planning/run.sh`, which enforces replay mode, removes provider keys and
  isolates the network. See `bench/planning/README.md` for the metric definitions.

  For each case it captures the exact arguments the architecture scenario passes to the public
  API, then calls that API directly with the recorded fixture, so no request leaves the process.
  Each case gets warm-up runs, two call-count passes (checked for determinism), one timestamped
  call trace for pre-transport counts, N timestamped boundary-trace runs, N untraced runs and N
  untraced `ReqLLM.plan/3` runs where the planner supports the case.
  """

  alias ReqLLM.ProviderTest.{Comprehensive, Evaluation, ImageGeneration, Speech, Transcription}
  alias ReqLLM.Test.CompatibilityScenario

  import ReqLLM.Test.Helpers, only: [fixture_opts: 3]

  @runs String.to_integer(System.get_env("PLAN_RUNS", "20"))
  @warmup String.to_integer(System.get_env("PLAN_WARMUP", "2"))
  @only System.get_env("PLAN_CASES")
  @json_path System.get_env("PLAN_JSON")
  @manifest_path Path.join(__DIR__, "counters.exs")
  @key_pattern ~r/(_API_KEY|^AWS_|^AZURE_|^GOOGLE_|_ACCESS_KEY_ID|_SECRET_ACCESS_KEY)/
  @stream_delivery_modules [
    ReqLLM.StreamServer,
    ReqLLM.StreamServer.Chunks,
    ReqLLM.StreamServer.Metadata,
    ReqLLM.StreamServer.Timers
  ]
  @lifecycle_variants [:early_exit, :cancel, :owner_kill, :owner_return]
  @lifecycle_count_passes 3
  @release_timeout_ms 5_000
  @whole_request_capture "await_exit"

  @text_models [
    {:openai_responses, :openai, "openai:gpt-6-luna",
     [:basic, :streaming, :tool_multi, :object_basic, :object_streaming]},
    {:openai_chat, :openai, "openai:chat-latest", [:basic, :streaming]},
    {:anthropic_messages, :anthropic, "anthropic:claude-haiku-4-5-20251001",
     [:basic, :streaming, :tool_multi, :object_basic, :object_streaming]},
    {:google, :google, "google:gemini-3.5-flash-lite",
     [:basic, :streaming, :tool_multi, :object_basic, :object_streaming]},
    {:azure_anthropic, :azure, "azure:claude-haiku-4-5", [:streaming, :object_streaming]},
    {:bedrock_cohere, :amazon_bedrock, "amazon_bedrock:cohere.command-r-plus-v1:0",
     [:basic, :streaming]},
    {:llmapi, :llmapi, "llmapi:gpt-4o-mini", [:basic, :streaming]}
  ]

  @scenario_api %{
    basic: {:generate_text, 3, :buffered, :chat},
    tool_multi: {:generate_text, 3, :buffered, :chat},
    streaming: {:stream_text, 3, :streamed, :chat},
    object_basic: {:generate_object, 4, :buffered, :object},
    object_streaming: {:stream_object, 4, :streamed, :object}
  }

  def main do
    guard_offline!()
    ensure_started()
    manifest = load_manifest()
    members = members(manifest)
    prod = production_mfas()
    cases = Enum.filter(cases(), &selected?/1)
    results = for c <- cases, do: measure(c, manifest, members, prod)
    reports = Enum.map(results, &report_case(&1, Keyword.keys(manifest.groups), members))
    meta = meta(manifest, members, prod)
    print(meta, reports)
    write_json(meta, reports)
    finish(reports)
  end

  defp guard_offline! do
    mode = ReqLLM.Test.Env.fixtures_mode()
    live = System.get_env("LIVE")
    keys = for {k, v} <- System.get_env(), v != "", k =~ @key_pattern, do: k

    cond do
      mode != :replay ->
        halt!("fixtures mode is #{inspect(mode)}; the baseline is replay-only")

      live not in [nil, "", "0", "false"] ->
        halt!("LIVE is set; the baseline never runs live")

      keys != [] ->
        halt!("provider credentials present in the environment: #{Enum.join(keys, ", ")}")

      true ->
        :ok
    end
  end

  defp ensure_started do
    Application.ensure_all_started(:req_llm)
    LLMDB.load(custom: Application.get_env(:llm_db, :custom, %{}))
    ReqLLM.TestSupport.FakeKeys.install!()
  end

  defp halt!(message) do
    IO.puts(:stderr, "planning baseline: #{message}")
    System.halt(2)
  end

  defp meta(manifest, members, prod) do
    %{
      runs: @runs,
      warmup: @warmup,
      elixir: System.version(),
      otp: System.otp_release(),
      manifest_sha256: sha256(File.read!(@manifest_path)),
      frozen_sha256:
        sha256(inspect(Map.take(manifest, [:groups, :provider_callbacks]), limit: :infinity)),
      boundaries_sha256: sha256(inspect(manifest.boundaries, limit: :infinity)),
      live_members: length(members),
      retired: Enum.map(manifest.retired, &describe_retired/1),
      successors: Enum.map(manifest.successors, &describe_successor/1),
      production_modules: prod |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length(),
      production_functions: length(prod),
      whole_request_capture: @whole_request_capture,
      capture_timeout_ms: @release_timeout_ms,
      delay_completion_ms: control_value("PLAN_DELAY_COMPLETION_MS"),
      delay_warmup_ms: control_value("PLAN_DELAY_WARMUP_MS"),
      preceding_work_ms: control_value("PLAN_PRECEDING_WORK_MS"),
      extra_other_calls: control_value("PLAN_EXTRA_OTHER_CALLS")
    }
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp describe_retired(r),
    do: %{
      group: r.group,
      mfa: mfa_str(r.mfa),
      pr: r.pr,
      successors: Enum.map(r.successors, &mfa_str/1)
    }

  defp describe_successor(s),
    do: %{
      group: s.group,
      mfa: mfa_str(s.mfa),
      replaces: Enum.map(s.replaces, &mfa_str/1),
      pr: s.pr
    }

  defp load_manifest do
    {manifest, _} = Code.eval_file(@manifest_path)
    check_manifest!(manifest)
    manifest
  end

  defp check_manifest!(manifest) do
    errors =
      missing_member_errors(manifest) ++
        retired_errors(manifest) ++
        successor_errors(manifest) ++ empty_group_errors(manifest)

    if errors != [] do
      IO.puts(:stderr, "planning baseline: counter manifest does not match the code:")
      Enum.each(errors, &IO.puts(:stderr, "  - " <> &1))

      IO.puts(
        :stderr,
        "A removed function would read as 0 calls. Declare its successor under `successors` (with `replaces`) before removing it, keep the old member in `groups`, and list it under `retired` with those successors (see README.md)."
      )

      System.halt(2)
    end
  end

  defp frozen_members(manifest, group) do
    case Keyword.fetch(manifest.groups, group) do
      {:ok, mfas} -> mfas
      :error -> []
    end
  end

  defp missing_member_errors(manifest) do
    retired = MapSet.new(manifest.retired, &{&1.group, &1.mfa})

    for {group, mfas} <- manifest.groups,
        mfa <- mfas,
        not defined?(mfa),
        not MapSet.member?(retired, {group, mfa}) do
      "#{group}: #{mfa_str(mfa)} is not defined and is not listed under `retired`"
    end
  end

  defp retired_errors(manifest) do
    successors = Map.new(manifest.successors, &{{&1.group, &1.mfa}, &1})

    duplicates =
      for {{group, mfa}, n} <- Enum.frequencies_by(manifest.retired, &{&1.group, &1.mfa}),
          n > 1 do
        "#{group}: #{mfa_str(mfa)} is listed under `retired` #{n} times"
      end

    entries =
      for r <- manifest.retired, error <- retired_entry_errors(manifest, successors, r), do: error

    duplicates ++ entries
  end

  defp retired_entry_errors(manifest, successors, r) do
    label = "#{r.group}: retired #{mfa_str(r.mfa)} (#{r.pr})"

    declared =
      if r.mfa in frozen_members(manifest, r.group),
        do: [],
        else: ["#{label} is not a member of `groups`; keep retired members in `groups`"]

    empty =
      if r.successors == [],
        do: ["#{label} names no successor"],
        else: []

    each =
      for s <- r.successors, error <- retired_successor_errors(successors, r, label, s), do: error

    declared ++ empty ++ each
  end

  defp retired_successor_errors(successors, r, label, s) do
    case Map.fetch(successors, {r.group, s}) do
      :error ->
        [
          "#{label} names successor #{mfa_str(s)} that is not listed under `successors` in group #{r.group}"
        ]

      {:ok, declared} ->
        if r.mfa in declared.replaces,
          do: [],
          else: ["#{label}: successor #{mfa_str(s)} does not list it under `replaces`"]
    end
  end

  defp successor_errors(manifest) do
    callbacks = provider_callback_members(manifest)

    for s <- manifest.successors,
        error <- successor_entry_errors(manifest, callbacks, s),
        do: error
  end

  defp successor_entry_errors(manifest, callbacks, s) do
    label = "#{s.group}: successor #{mfa_str(s.mfa)} (#{s.pr})"

    group =
      if Keyword.has_key?(manifest.groups, s.group),
        do: [],
        else: ["#{label} names an unknown group"]

    defined = if defined?(s.mfa), do: [], else: ["#{label} is not defined"]

    replaces =
      if s.replaces == [], do: ["#{label} replaces nothing"], else: []

    unknown =
      for r <- s.replaces,
          r not in frozen_members(manifest, s.group),
          {s.group, :provider_callback, r} not in callbacks do
        "#{label} replaces #{mfa_str(r)}, which is not a member of group #{s.group}"
      end

    group ++ defined ++ replaces ++ unknown
  end

  defp empty_group_errors(manifest) do
    for {group, _} <- manifest.groups, live_in_group(manifest, group) == [] do
      "#{group}: no live member left to count"
    end
  end

  defp live_in_group(manifest, group) do
    frozen = for mfa <- Keyword.fetch!(manifest.groups, group), defined?(mfa), do: mfa
    successors = for s <- manifest.successors, s.group == group, defined?(s.mfa), do: s.mfa
    frozen ++ successors
  end

  defp defined?({m, f, a}) do
    case Code.ensure_loaded(m) do
      {:module, _} ->
        Enum.any?(m.module_info(:functions), fn {name, arity} ->
          name == f and (a == :_ or a == arity)
        end)

      _ ->
        false
    end
  end

  defp members(manifest) do
    frozen = for {g, mfas} <- manifest.groups, mfa <- mfas, defined?(mfa), do: {g, :frozen, mfa}
    successors = for s <- manifest.successors, defined?(s.mfa), do: {s.group, :successor, s.mfa}
    callbacks = provider_callback_members(manifest)
    Enum.uniq_by(frozen ++ successors ++ callbacks, fn {g, _, mfa} -> {g, mfa} end)
  end

  defp provider_callback_members(manifest) do
    mods = provider_modules()

    for {group, callbacks} <- manifest.provider_callbacks,
        {callback, arity} <- callbacks,
        mod <- mods,
        defined?({mod, callback, arity}) do
      {group, :provider_callback, {mod, callback, arity}}
    end
  end

  defp provider_modules do
    for id <- ReqLLM.Providers.list(),
        {:ok, mod} <- [ReqLLM.Providers.get(id)],
        production_module?(mod),
        uniq: true,
        do: mod
  end

  defp production_module?(mod) do
    case mod.module_info(:compile)[:source] do
      source when is_list(source) -> not String.contains?(List.to_string(source), "/test/")
      _ -> false
    end
  end

  defp production_mfas do
    for app <- [:req_llm, :llm_db],
        mod <- Application.spec(app, :modules),
        match?({:module, _}, Code.ensure_loaded(mod)),
        production_module?(mod),
        {f, a} <- mod.module_info(:functions),
        f not in [:module_info, :__info__],
        do: {mod, f, a}
  end

  defp cases do
    text =
      for {label, provider, spec, scenarios} <- @text_models, scenario <- scenarios do
        {fun, arity, mode, plan_op} = Map.fetch!(@scenario_api, scenario)

        %{
          label: "#{label}_#{scenario}",
          provider: provider,
          spec: spec,
          mode: mode,
          api: {fun, arity},
          plan_op: if(provider in [:openai, :anthropic], do: plan_op),
          thunk: fn -> apply(Comprehensive, scenario, [provider, spec]) end
        }
      end

    text ++ other_operations()
  end

  defp other_operations do
    [
      op(:embed_single, :openai, "openai:text-embedding-3-small", :buffered, {:embed, 3}, fn ->
        ReqLLM.embed(
          "openai:text-embedding-3-small",
          "Hello world",
          fixture_opts(:openai, CompatibilityScenario.fixture!(:embed_basic), [])
        )
      end),
      op(:embed_batch, :openai, "openai:text-embedding-3-small", :buffered, {:embed, 3}, fn ->
        ReqLLM.embed(
          "openai:text-embedding-3-small",
          ["Hello world", "How are you?", "Testing embeddings"],
          fixture_opts(:openai, CompatibilityScenario.fixture!(:embed_batch), [])
        )
      end),
      op(:evaluate_openai, :openai, "openai:gpt-6-luna", :buffered, {:evaluate, 4}, fn ->
        Evaluation.delivery(
          :openai,
          "openai:gpt-6-luna",
          :evaluate_basic,
          "The delivery is late."
        )
      end),
      op(:evaluate_google, :google, "google:gemini-decision-1", :buffered, {:evaluate, 4}, fn ->
        Evaluation.mixed(:google, "google:gemini-decision-1")
      end),
      op(
        :transcribe_openrouter,
        :openrouter,
        "openrouter:elevenlabs/scribe-v2",
        :buffered,
        {:transcribe, 3},
        fn ->
          ReqLLM.transcribe(
            "openrouter:elevenlabs/scribe-v2",
            {:binary, Transcription.sample_audio(), "audio/wav"},
            fixture_opts(:openrouter, CompatibilityScenario.fixture!(:transcription_basic),
              language: "en"
            )
          )
        end
      ),
      op(
        :speak_elevenlabs,
        :elevenlabs,
        "elevenlabs:eleven_flash_v2_5",
        :buffered,
        {:speak, 3},
        fn ->
          ReqLLM.speak(
            "elevenlabs:eleven_flash_v2_5",
            "Hello, this is a short fixture test.",
            fixture_opts(
              :elevenlabs,
              CompatibilityScenario.fixture!(:speech_basic),
              Speech.options(:elevenlabs)
            )
          )
        end
      ),
      op(:image_xai, :xai, "xai:grok-imagine-image", :buffered, {:generate_image, 3}, fn ->
        ReqLLM.generate_image(
          "xai:grok-imagine-image",
          ImageGeneration.prompt(:xai),
          fixture_opts(
            :xai,
            CompatibilityScenario.fixture!(:image_basic),
            ImageGeneration.provider_opts(:xai)
          )
        )
      end),
      op(:rerank_cohere, :cohere, "cohere:rerank-v3.5", :buffered, {:rerank, 2}, fn ->
        ReqLLM.rerank(
          "cohere:rerank-v3.5",
          fixture_opts(:cohere, CompatibilityScenario.fixture!(:rerank_basic),
            query: "capital of the United States",
            documents: ["Carson City", "Washington, D.C.", "Saipan"],
            top_n: 2
          )
        )
      end)
    ]
  end

  defp op(label, provider, spec, mode, api, thunk) do
    %{
      label: Atom.to_string(label),
      provider: provider,
      spec: spec,
      mode: mode,
      api: api,
      plan_op: nil,
      thunk: thunk
    }
  end

  defp selected?(%{label: label}) do
    case @only do
      nil -> true
      filter -> filter |> String.split(",", trim: true) |> Enum.any?(&String.contains?(label, &1))
    end
  end

  defp measure(c, manifest, members, prod) do
    IO.puts(:stderr, "measuring #{c.label}")
    preceding_work(c)
    idle = MapSet.new(Process.list())
    args = capture_args(c)
    for _ <- 1..@warmup, do: run(c.mode, c.api, args)
    delay_warmup(c)

    Process.put(:plan_extra_other_calls_pending, true)

    {pass1, whole_stable, whole_attempts, whole_history} =
      stable(fn -> count_pass(c, args, members, prod, idle) end, &(&1.members == &2.members))

    phase = phase_pass(c, args, manifest, members, prod, idle)
    spans = for _ <- 1..@runs, do: span_run(c, args, manifest)
    totals = for _ <- 1..@runs, do: elem(:timer.tc(fn -> run(c.mode, c.api, args) end), 0)

    %{
      lifecycle: lifecycle(c, args, prod, idle),
      case: c,
      args_fixture: fixture_of(args),
      pass: pass1,
      whole_history: whole_history,
      deterministic: whole_stable and phase.deterministic,
      attempts: %{whole: whole_attempts, pre_transport: phase.attempts},
      pre_transport: phase.counts,
      pre_transport_history: phase.history,
      pre_transport_drains: phase.drains,
      pre_transport_total: {phase.total, phase.total_max},
      spans: spans,
      totals: totals,
      diagnostic: diagnostic_runs(c, args)
    }
  end

  defp stable(fun, same?) do
    max_attempts = 6

    {last, stable?, attempts, history} =
      Enum.reduce_while(1..max_attempts, {nil, false, 0, []}, fn n, {prev, _, _, history} ->
        cur = fun.()
        history = [cur | history]

        cond do
          prev != nil and same?.(prev, cur) -> {:halt, {cur, true, n, history}}
          n == max_attempts -> {:halt, {cur, false, n, history}}
          true -> {:cont, {cur, false, n, history}}
        end
      end)

    {last, stable?, attempts, history}
  end

  defp fixture_of(args) do
    args |> List.last() |> then(fn opts -> if Keyword.keyword?(opts), do: opts[:fixture] end)
  end

  defp run(:buffered, {fun, _arity}, args) do
    {:ok, _} = apply(ReqLLM, fun, args)
  end

  defp run(:streamed, {fun, _arity}, args) do
    {:ok, stream} = apply(ReqLLM, fun, args)
    {:ok, %ReqLLM.Response{}} = ReqLLM.StreamResponse.to_response(stream)
  end

  defp start_collector, do: spawn(fn -> collect([]) end)

  defp collect(acc) do
    receive do
      {:dump, from} -> send(from, {:dump, Enum.reverse(acc)})
      msg -> collect([msg | acc])
    end
  end

  defp dump(collector) do
    Process.sleep(100)
    send(collector, {:dump, self()})

    receive do
      {:dump, msgs} -> msgs
    after
      10_000 -> raise "trace collector did not answer"
    end
  end

  defp capture_args(%{api: {fun, arity}} = c) do
    collector = start_collector()
    :erlang.trace_pattern({ReqLLM, fun, arity}, true, [:local])
    :erlang.trace(self(), true, [:call, {:tracer, collector}])
    c.thunk.()
    :erlang.trace(self(), false, [:call])
    :erlang.trace_pattern({ReqLLM, fun, arity}, false, [:local])

    case Enum.find(dump(collector), &match?({:trace, _, :call, {ReqLLM, ^fun, _}}, &1)) do
      {:trace, _pid, :call, {ReqLLM, _f, args}} -> args
      nil -> raise "did not capture ReqLLM.#{fun}/#{arity} arguments for #{c.label}"
    end
  end

  defp count_pass(c, args, members, prod, idle) do
    drain = drain(idle)
    mfas = Enum.map(members, fn {_g, _kind, mfa} -> mfa end)
    prod_modules = prod |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    for mfa <- mfas, do: :erlang.trace_pattern(mfa, true, [:local, :call_count])
    for m <- prod_modules, do: :erlang.trace_pattern({m, :_, :_}, true, [:local, :call_count])
    for mfa <- mfas, do: :erlang.trace_pattern(mfa, :restart, [:local, :call_count])
    for m <- prod_modules, do: :erlang.trace_pattern({m, :_, :_}, :restart, [:local, :call_count])
    before = MapSet.new(Process.list())
    delay_completion(c)
    extra_other_calls()
    run(c.mode, c.api, args)
    capture = await_capture(before)

    members_counts =
      for {g, _kind, {m, f, a} = mfa} <- members, do: {{g, mfa}, member_count(m, f, a)}

    production_counts = Enum.map(prod, fn {m, f, a} -> {m, exact_count(m, f, a)} end)
    production_total = production_counts |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    stream_delivery_total =
      for {m, n} <- production_counts,
          m in @stream_delivery_modules,
          reduce: 0,
          do: (acc -> acc + n)

    for m <- prod_modules, do: :erlang.trace_pattern({m, :_, :_}, false, [:local, :call_count])
    for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:local, :call_count])

    %{
      members: Map.new(members_counts),
      production_total: production_total,
      stream_delivery_total: stream_delivery_total,
      capture: capture,
      drain: drain
    }
  end

  defp control_value(name) do
    case System.get_env(name) do
      nil -> nil
      "" -> nil
      ms -> String.to_integer(ms)
    end
  end

  defp extra_other_calls do
    with true <- Process.delete(:plan_extra_other_calls_pending),
         n when is_integer(n) <- control_value("PLAN_EXTRA_OTHER_CALLS") do
      for _ <- 1..n//1, do: ReqLLM.Debug.enabled?()
    end

    :ok
  end

  defp delay_completion(c) do
    case control_value("PLAN_DELAY_COMPLETION_MS") do
      nil -> :ok
      ms -> delayed_model_resolution(c, ms)
    end
  end

  defp delay_warmup(c) do
    case control_value("PLAN_DELAY_WARMUP_MS") do
      nil -> :ok
      ms -> delayed_model_resolution(c, ms)
    end
  end

  defp preceding_work(c) do
    case control_value("PLAN_PRECEDING_WORK_MS") do
      nil ->
        :ok

      ms ->
        until = System.monotonic_time(:millisecond) + ms
        spawn(fn -> resolve_until(c.spec, until) end)
        :ok
    end
  end

  defp resolve_until(spec, until) do
    if System.monotonic_time(:millisecond) < until do
      ReqLLM.model(spec)
      resolve_until(spec, until)
    end
  end

  defp delayed_model_resolution(c, ms) do
    spawn(fn ->
      Process.sleep(ms)
      ReqLLM.model(c.spec)
    end)

    :ok
  end

  defp drain(idle), do: settle(idle, :earlier_processes_running)

  defp await_capture(before), do: settle(before, :processes_running)

  defp settle(before, exit_reason) do
    started = System.monotonic_time(:microsecond)
    deadline = deadline()

    case await_exits(before, deadline) do
      {:ok, waited_for} ->
        if await_quiet(deadline) == :ok,
          do: finish_wait({:ok, waited_for}, before, started, nil),
          else: busy_wait(started, waited_for)

      timeout ->
        finish_wait(timeout, before, started, exit_reason)
    end
  end

  defp busy_wait(started, waited_for) do
    %{
      complete: false,
      reason: :processes_busy,
      wait_us: System.monotonic_time(:microsecond) - started,
      processes_awaited: waited_for,
      unfinished:
        for(pid <- Process.list() -- [self()], not quiet?(pid), do: describe_process(pid))
    }
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @release_timeout_ms

  defp await_exits(before, deadline, waited_for \\ 0) do
    case started_since(before) do
      [] ->
        {:ok, waited_for}

      pids ->
        refs = Enum.map(pids, &Process.monitor/1)

        if Enum.all?(refs, &down?(&1, deadline)),
          do: await_exits(before, deadline, waited_for + length(pids)),
          else: {:timeout, waited_for}
    end
  end

  defp await_quiet(deadline) do
    cond do
      Enum.all?(Process.list() -- [self()], &quiet?/1) ->
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(1)
        await_quiet(deadline)

      true ->
        :busy
    end
  end

  defp quiet?(pid) do
    Process.info(pid, [:status, :message_queue_len]) in [
      nil,
      [status: :waiting, message_queue_len: 0]
    ]
  end

  defp finish_wait({:ok, waited_for}, _before, started, _reason) do
    %{
      complete: true,
      wait_us: System.monotonic_time(:microsecond) - started,
      processes_awaited: waited_for,
      unfinished: []
    }
  end

  defp finish_wait({:timeout, waited_for}, before, started, reason) do
    %{
      complete: false,
      reason: reason,
      wait_us: System.monotonic_time(:microsecond) - started,
      processes_awaited: waited_for,
      unfinished: Enum.map(started_since(before), &describe_process/1)
    }
  end

  defp started_since(before), do: Enum.reject(Process.list(), &MapSet.member?(before, &1))

  defp describe_process(pid) do
    case Process.info(pid, [:dictionary, :current_function]) do
      [dictionary: dictionary, current_function: current] ->
        "#{inspect(Keyword.get(dictionary, :"$initial_call"))} in #{inspect(current)}"

      nil ->
        "#{inspect(pid)} (exited)"
    end
  end

  defp lifecycle(%{mode: :streamed} = c, args, prod, idle) do
    level = Logger.level()
    Logger.configure(level: :none)

    try do
      Map.new(@lifecycle_variants, fn variant ->
        passes =
          for _ <- 1..@lifecycle_count_passes, do: lifecycle_count(c, args, prod, variant, idle)

        runs = for _ <- 1..@runs, do: lifecycle_run(c, args, variant)
        {variant, %{passes: passes, runs: runs}}
      end)
    after
      Logger.configure(level: level)
    end
  end

  defp lifecycle(_c, _args, _prod, _idle), do: nil

  defp lifecycle_count(c, args, prod, variant, idle) do
    drain = drain(idle)
    modules = prod |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    for m <- modules, do: :erlang.trace_pattern({m, :_, :_}, true, [:local, :call_count])
    for m <- modules, do: :erlang.trace_pattern({m, :_, :_}, :restart, [:local, :call_count])
    run = lifecycle_run(c, args, variant)
    counts = Enum.map(prod, fn {m, f, a} -> {m, exact_count(m, f, a)} end)
    for m <- modules, do: :erlang.trace_pattern({m, :_, :_}, false, [:local, :call_count])

    %{
      run: run,
      production_total: counts |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
      stream_delivery_total:
        for({m, n} <- counts, m in @stream_delivery_modules, reduce: 0, do: (acc -> acc + n)),
      drain: drain
    }
  end

  defp lifecycle_run(%{api: {fun, _arity}}, args, variant) do
    servers_before = live(ReqLLM.StreamServer)
    handles_before = live(ReqLLM.StreamResponse.MetadataHandle)
    {response, owner} = lifecycle_open(fun, args, variant)
    servers = new_live(ReqLLM.StreamServer, servers_before)
    handles = new_live(ReqLLM.StreamResponse.MetadataHandle, handles_before)
    producers = Enum.flat_map(servers, &producer/1)
    transport_refs = Enum.map(servers ++ producers, &Process.monitor/1)
    handle_refs = Enum.map(handles, &Process.monitor/1)
    started = System.monotonic_time(:microsecond)
    lifecycle_trigger(variant, response, owner)
    transport_us = await_down(transport_refs, started)

    {handle_us, held} =
      if variant == :owner_return do
        held = Enum.all?(handles, &Process.alive?/1)
        ReqLLM.StreamResponse.close(response)
        {await_down(handle_refs, started), held}
      else
        {await_down(handle_refs, started), false}
      end

    ReqLLM.StreamResponse.close(response)

    %{
      servers: length(servers),
      producers: length(producers),
      handles: length(handles),
      transport_release_us: transport_us,
      handle_release_us: handle_us,
      handle_held_until_close: held
    }
  end

  defp lifecycle_open(fun, args, variant) when variant in [:owner_kill, :owner_return] do
    parent = self()

    owner =
      spawn(fn ->
        {:ok, response} = apply(ReqLLM, fun, args)
        send(parent, {:lifecycle_opened, self(), response})

        receive do
          :lifecycle_return -> :ok
        end
      end)

    receive do
      {:lifecycle_opened, ^owner, response} -> {response, owner}
    after
      @release_timeout_ms -> raise "lifecycle owner did not open the stream"
    end
  end

  defp lifecycle_open(fun, args, _variant) do
    {:ok, response} = apply(ReqLLM, fun, args)
    {response, nil}
  end

  defp lifecycle_trigger(:early_exit, response, _owner), do: Enum.take(response.stream, 1)
  defp lifecycle_trigger(:cancel, response, _owner), do: ReqLLM.StreamResponse.close(response)
  defp lifecycle_trigger(:owner_kill, _response, owner), do: Process.exit(owner, :kill)
  defp lifecycle_trigger(:owner_return, _response, owner), do: send(owner, :lifecycle_return)

  defp live(module) do
    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        Keyword.get(dictionary, :"$initial_call") == {module, :init, 1},
        into: MapSet.new(),
        do: pid
  end

  defp new_live(module, before),
    do: module |> live() |> MapSet.difference(before) |> MapSet.to_list()

  defp producer(server) do
    case :sys.get_state(server) do
      %{http_task: pid} when is_pid(pid) -> [pid]
      %{http_task: %Task{pid: pid}} -> [pid]
      _ -> []
    end
  catch
    :exit, _ -> []
  end

  defp await_down(refs, started) do
    deadline = System.monotonic_time(:millisecond) + @release_timeout_ms

    if Enum.all?(refs, &down?(&1, deadline)),
      do: System.monotonic_time(:microsecond) - started
  end

  defp down?(ref, deadline) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> true
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  defp member_count(m, f, :_) do
    m.module_info(:functions)
    |> Enum.filter(fn {name, _} -> name == f end)
    |> Enum.map(fn {_, a} -> exact_count(m, f, a) end)
    |> Enum.sum()
  end

  defp member_count(m, f, a), do: exact_count(m, f, a)

  defp exact_count(m, f, a) do
    case :erlang.trace_info({m, f, a}, :call_count) do
      {:call_count, n} when is_integer(n) -> n
      _ -> 0
    end
  end

  defp boundary_mfas(manifest, mode, {fun, arity}) do
    b = manifest.boundaries

    %{
      entry: [{ReqLLM, fun, arity}],
      plan_built: b.plan_built,
      provider_prepare: b.provider_prepare,
      stream_start: b.stream_start,
      provider_attach: b.provider_attach,
      prepared: b.prepared[mode]
    }
  end

  defp traced(c, args, boundaries) do
    collector = start_collector()
    ms = [{:_, [], [{:return_trace}]}]
    mfas = boundaries |> Map.values() |> List.flatten() |> Enum.uniq()
    for mfa <- mfas, do: :erlang.trace_pattern(mfa, ms, [:local])
    :erlang.trace(:all, true, [:call, :monotonic_timestamp, {:tracer, collector}])
    run(c.mode, c.api, args)
    Process.sleep(50)
    :erlang.trace(:all, false, [:call, :monotonic_timestamp])
    for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:local])
    collector |> dump() |> normalize_events()
  end

  defp span_run(c, args, manifest) do
    boundaries = boundary_mfas(manifest, c.mode, c.api)
    c |> traced(args, boundaries) |> spans(boundaries, c.mode)
  end

  @required_spans %{
    buffered: [:plan_built_us, :provider_prepare_us, :pre_transport_us],
    streamed: [:plan_built_us, :stream_start_us, :provider_attach_us, :pre_transport_us]
  }

  defp spans(events, b, mode) do
    t0 = first_ts(events, :call, b.entry)
    plan = first_ts(events, :return_from, b.plan_built)
    prepared = first_ts(events, :return_from, b.prepared)
    prepare = call_span(events, b.provider_prepare)
    attach = call_span(events, b.provider_attach)
    start = first_ts(events, :call, b.stream_start)

    pre_transport = delta(prepared, t0)
    prepare_us = prepare && prepare_span_us(prepare)
    start_us = if mode == :streamed, do: delta(attach && elem(attach, 0), start)
    attach_us = attach && delta(elem(attach, 1), elem(attach, 0))

    %{
      plan_built_us: delta(plan, t0),
      provider_prepare_us: prepare_us,
      stream_start_us: start_us,
      provider_attach_us: attach_us,
      core_us:
        pre_transport &&
          pre_transport - Enum.sum(Enum.reject([prepare_us, start_us, attach_us], &is_nil/1)),
      pre_transport_us: pre_transport
    }
    |> mark_required(mode)
  end

  defp mark_required(spans, mode) do
    missing = for key <- @required_spans[mode], is_nil(Map.fetch!(spans, key)), do: key
    Map.put(spans, :missing, missing)
  end

  defp prepare_span_us({call, return}), do: delta(return, call)

  defp call_span(events, mfas) do
    with call when not is_nil(call) <- first_ts(events, :call, mfas),
         return when not is_nil(return) <- first_ts_after(events, :return_from, mfas, call) do
      {call, return}
    else
      _ -> nil
    end
  end

  defp delta(nil, _), do: nil
  defp delta(_, nil), do: nil
  defp delta(a, b), do: us(a - b)

  defp phase_pass(c, args, manifest, members, prod, idle) do
    boundaries = boundary_mfas(manifest, c.mode, c.api)

    {last, stable?, attempts, history} =
      stable(
        fn -> phase_once(c, args, boundaries, members, prod, idle) end,
        &(&1.counts == &2.counts)
      )

    totals = Enum.map(history, & &1.total)

    %{
      counts: last.counts,
      total: Enum.min(totals),
      total_max: Enum.max(totals),
      deterministic: stable?,
      attempts: attempts,
      history: Enum.map(history, & &1.counts),
      drains: Enum.map(history, & &1.drain)
    }
  end

  defp phase_once(c, args, boundaries, members, prod, idle) do
    drain = drain(idle)
    prod_modules = prod |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    for m <- prod_modules, do: :erlang.trace_pattern({m, :_, :_}, true, [:local])
    events = traced(c, args, boundaries)
    for m <- prod_modules, do: :erlang.trace_pattern({m, :_, :_}, false, [:local])
    t_prep = first_ts(events, :return_from, boundaries.prepared)

    calls =
      if t_prep,
        do: Enum.filter(events, fn {k, _m, ts} -> k == :call and ts <= t_prep end),
        else: []

    index = Map.new(members, fn {g, _k, mfa} -> {mfa, g} end)

    counts =
      calls
      |> Enum.map(fn {_, {m, f, a}, _} -> group_for(index, m, f, a) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.frequencies()

    %{counts: counts, total: length(calls), drain: drain}
  end

  defp group_for(index, m, f, a), do: Map.get(index, {m, f, a}) || Map.get(index, {m, f, :_})

  defp normalize_events(msgs), do: for(msg <- msgs, event = normalize_event(msg), do: event)

  defp normalize_event({:trace_ts, _pid, :call, {m, f, a}, ts}),
    do: {:call, {m, f, length(a)}, ts}

  defp normalize_event({:trace_ts, _pid, :return_from, mfa, _ret, ts}),
    do: {:return_from, mfa, ts}

  defp normalize_event(_), do: nil

  defp first_ts(events, kind, mfas) do
    case Enum.find(events, fn {k, m, _} -> k == kind and m in mfas end) do
      {_, _, ts} -> ts
      nil -> nil
    end
  end

  defp first_ts_after(events, kind, mfas, ts_min) do
    case Enum.find(events, fn {k, m, ts} -> k == kind and m in mfas and ts >= ts_min end) do
      {_, _, ts} -> ts
      nil -> nil
    end
  end

  defp us(native), do: System.convert_time_unit(native, :native, :nanosecond) / 1000

  defp diagnostic_runs(%{plan_op: nil}, _args), do: nil

  defp diagnostic_runs(%{plan_op: op, mode: mode}, args) do
    spec = hd(args)

    opts =
      List.last(args)
      |> Keyword.drop([:fixture])
      |> then(&if(mode == :streamed, do: Keyword.put(&1, :stream, true), else: &1))

    case ReqLLM.plan(spec, op, opts) do
      {:ok, _} ->
        for(_ <- 1..@runs, do: elem(:timer.tc(fn -> ReqLLM.plan(spec, op, opts) end), 0))

      {:error, _} ->
        nil
    end
  end

  defp stats(nil), do: nil

  defp stats(list) do
    list = Enum.reject(list, &is_nil/1)

    if list == [] do
      nil
    else
      sorted = Enum.sort(list)
      n = length(sorted)

      median =
        if rem(n, 2) == 1,
          do: Enum.at(sorted, div(n, 2)),
          else: (Enum.at(sorted, div(n, 2) - 1) + Enum.at(sorted, div(n, 2))) / 2

      %{
        median: round(median),
        min: round(hd(sorted)),
        p90: round(Enum.at(sorted, min(n - 1, ceil(n * 0.9) - 1))),
        max: round(List.last(sorted)),
        n: n
      }
    end
  end

  defp stat_str(nil), do: "n/a"
  defp stat_str(s), do: "median #{s.median}us min #{s.min} p90 #{s.p90} max #{s.max}"

  defp span_stats(spans, key), do: stats(Enum.map(spans, &Map.fetch!(&1, key)))

  defp group_rows(r, members_groups) do
    for g <- members_groups do
      rows = for {{^g, mfa}, n} <- r.pass.members, do: {mfa, n}
      kinds = Map.new(r.members, fn {gg, kind, mfa} -> {{gg, mfa}, kind} end)
      total = rows |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      by_kind = fn kind ->
        rows
        |> Enum.filter(fn {mfa, _} -> kinds[{g, mfa}] == kind end)
        |> Enum.map(&elem(&1, 1))
        |> Enum.sum()
      end

      detail =
        rows
        |> Enum.filter(fn {_, n} -> n > 0 end)
        |> Enum.sort_by(fn {mfa, _} -> mfa_str(mfa) end)
        |> Map.new(fn {mfa, n} -> {mfa_str(mfa), n} end)

      %{
        group: g,
        whole: total,
        frozen: by_kind.(:frozen) + by_kind.(:provider_callback),
        successors: by_kind.(:successor),
        pre_transport: Map.get(r.pre_transport, g, 0),
        members: detail
      }
    end
  end

  defp mfa_str({m, f, a}) do
    mod = m |> inspect() |> String.replace_prefix("ReqLLM.", "")
    "#{mod}.#{f}/#{if a == :_, do: "*", else: a}"
  end

  defp report_case(r, group_names, members) do
    r = Map.put(r, :members, members)
    spans = r.spans
    rows = group_rows(r, group_names)

    %{
      label: r.case.label,
      provider: r.case.provider,
      spec: r.case.spec,
      mode: r.case.mode,
      api: "ReqLLM.#{elem(r.case.api, 0)}/#{elem(r.case.api, 1)}",
      fixture: r.args_fixture,
      deterministic: r.deterministic,
      attempts: r.attempts,
      timing_us: %{
        plan_built: span_stats(spans, :plan_built_us),
        provider_prepare: span_stats(spans, :provider_prepare_us),
        stream_start: span_stats(spans, :stream_start_us),
        provider_attach: span_stats(spans, :provider_attach_us),
        core: span_stats(spans, :core_us),
        pre_transport: span_stats(spans, :pre_transport_us),
        end_to_end: stats(r.totals),
        diagnostic_plan: stats(r.diagnostic)
      },
      boundary_missing: spans |> Enum.flat_map(& &1.missing) |> Enum.uniq(),
      groups: rows,
      production_calls: whole_request_calls(r),
      whole_request_capture: capture_report(r.whole_history),
      drain: drain_report(r),
      named_count_agreement: %{
        whole_request: agreement(Enum.map(r.whole_history, &by_group/1)),
        pre_transport: agreement(r.pre_transport_history)
      },
      other_count_agreement: other_agreement(r.whole_history),
      lifecycle: lifecycle_report(r.lifecycle)
    }
  end

  defp drain_report(r) do
    lifecycle_passes =
      for {_variant, %{passes: passes}} <- r.lifecycle || %{}, pass <- passes, do: pass

    drains =
      Enum.map(r.whole_history, & &1.drain) ++
        r.pre_transport_drains ++ Enum.map(lifecycle_passes, & &1.drain)

    failed = Enum.reject(drains, & &1.complete)

    %{
      complete: failed == [],
      passes: length(drains),
      failed_passes: length(failed),
      wait_us_max: drains |> Enum.map(& &1.wait_us) |> Enum.max(),
      processes_awaited_max: drains |> Enum.map(& &1.processes_awaited) |> Enum.max(),
      unfinished: failed |> Enum.flat_map(& &1.unfinished) |> Enum.uniq(),
      reasons: failed |> Enum.map(& &1.reason) |> Enum.uniq()
    }
  end

  defp by_group(%{members: members}) do
    Enum.reduce(members, %{}, fn {{g, mfa}, n}, acc ->
      Map.update(acc, g, %{mfa => n}, &Map.put(&1, mfa, n))
    end)
  end

  defp agreement(passes) do
    groups = passes |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    %{
      passes: length(passes),
      distinct: passes |> Enum.uniq() |> length(),
      groups_differing:
        for(
          g <- groups,
          passes |> Enum.map(&Map.get(&1, g)) |> Enum.uniq() |> length() > 1,
          do: g
        )
    }
  end

  defp other_agreement(history) do
    clean = Enum.filter(history, &(&1.capture.complete and &1.drain.complete))
    other = Enum.map(clean, &(&1.production_total - &1.stream_delivery_total))

    %{
      passes: length(clean),
      distinct: other |> Enum.uniq() |> length(),
      values: other |> Enum.uniq() |> Enum.sort(),
      named_counts_agreed: clean |> Enum.map(& &1.members) |> Enum.uniq() |> length() <= 1
    }
  end

  defp capture_report(history) do
    captures = Enum.map(history, & &1.capture)
    incomplete = Enum.reject(captures, & &1.complete)

    %{
      complete: incomplete == [],
      passes: length(captures),
      incomplete_passes: length(incomplete),
      wait_us_max: captures |> Enum.map(& &1.wait_us) |> Enum.max(),
      processes_awaited_max: captures |> Enum.map(& &1.processes_awaited) |> Enum.max(),
      unfinished: incomplete |> Enum.flat_map(& &1.unfinished) |> Enum.uniq(),
      reasons: incomplete |> Enum.map(& &1.reason) |> Enum.uniq()
    }
  end

  defp lifecycle_report(nil), do: nil

  defp lifecycle_report(lifecycle) do
    Map.new(@lifecycle_variants, fn variant ->
      %{passes: passes, runs: runs} = Map.fetch!(lifecycle, variant)
      all = runs ++ Enum.map(passes, & &1.run)
      totals = Enum.map(passes, & &1.production_total)
      delivery = Enum.map(passes, & &1.stream_delivery_total)

      {variant,
       %{
         runs: length(runs),
         count_passes: length(passes),
         processes: %{
           servers: all |> Enum.map(& &1.servers) |> Enum.uniq() |> Enum.sort(),
           producers: all |> Enum.map(& &1.producers) |> Enum.uniq() |> Enum.sort(),
           handles: all |> Enum.map(& &1.handles) |> Enum.uniq() |> Enum.sort()
         },
         transport_unreleased: Enum.count(all, &is_nil(&1.transport_release_us)),
         handle_unreleased: Enum.count(all, &is_nil(&1.handle_release_us)),
         handle_held_until_close: Enum.count(all, & &1.handle_held_until_close),
         timing_us: %{
           transport_release: stats(Enum.map(runs, & &1.transport_release_us)),
           handle_release: stats(Enum.map(runs, & &1.handle_release_us))
         },
         production_calls: %{
           total_min: Enum.min(totals),
           total_max: Enum.max(totals),
           stream_delivery_min: Enum.min(delivery),
           stream_delivery_max: Enum.max(delivery),
           excluding_stream_delivery_min: Enum.min(Enum.zip_with(totals, delivery, &(&1 - &2))),
           excluding_stream_delivery_max: Enum.max(Enum.zip_with(totals, delivery, &(&1 - &2)))
         }
       }}
    end)
  end

  defp whole_request_calls(r) do
    totals = Enum.map(r.whole_history, & &1.production_total)
    delivery = Enum.map(r.whole_history, & &1.stream_delivery_total)
    rest = Enum.zip_with(totals, delivery, &(&1 - &2))

    %{
      whole_request: r.pass.production_total,
      whole_request_min: Enum.min(totals),
      whole_request_max: Enum.max(totals),
      whole_request_passes: length(totals),
      stream_delivery_min: Enum.min(delivery),
      stream_delivery_max: Enum.max(delivery),
      excluding_stream_delivery_min: Enum.min(rest),
      excluding_stream_delivery_max: Enum.max(rest),
      pre_transport_min: elem(r.pre_transport_total, 0),
      pre_transport_max: elem(r.pre_transport_total, 1)
    }
  end

  defp print(meta, reports) do
    IO.puts("# Planning baseline (runs=#{meta.runs}, warmup=#{meta.warmup})")
    IO.puts("System: Elixir #{meta.elixir} / OTP #{meta.otp}")
    IO.puts("Manifest sha256: #{meta.manifest_sha256}")

    IO.puts(
      "Frozen counter sha256: #{meta.frozen_sha256}; boundaries sha256: #{meta.boundaries_sha256}"
    )

    IO.puts(
      "Live counter members: #{meta.live_members}; retired: #{length(meta.retired)}; successors: #{length(meta.successors)}"
    )

    IO.puts(
      "Production modules traced for name-agnostic totals: #{meta.production_modules} (#{meta.production_functions} functions)"
    )

    IO.puts(
      "Counted passes: start after every process left by earlier runs of the case has exited and no process is running or has queued messages, and close after every process the call started has exited and no process is running or has queued messages, each within #{meta.capture_timeout_ms} ms"
    )

    if meta.delay_completion_ms do
      IO.puts(
        "CONTROL RUN: PLAN_DELAY_COMPLETION_MS=#{meta.delay_completion_ms} adds a model resolution that finishes after the call; not a baseline"
      )
    end

    if meta.preceding_work_ms do
      IO.puts(
        "CONTROL RUN: PLAN_PRECEDING_WORK_MS=#{meta.preceding_work_ms} resolves the model in a loop for that long in a process started before each case; not a baseline"
      )
    end

    if meta.extra_other_calls do
      IO.puts(
        "CONTROL RUN: PLAN_EXTRA_OTHER_CALLS=#{meta.extra_other_calls} adds that many ReqLLM.Debug.enabled?/0 calls to the first whole-request pass of each case; not a baseline"
      )
    end

    if meta.delay_warmup_ms do
      IO.puts(
        "CONTROL RUN: PLAN_DELAY_WARMUP_MS=#{meta.delay_warmup_ms} adds a model resolution that finishes after warm-up; not a baseline"
      )
    end

    IO.puts("")

    for r <- reports do
      IO.puts("## #{r.label} #{r.mode} (#{r.spec}, #{r.api}, fixture #{r.fixture})")

      IO.puts(
        "plan built (entry -> first RequestPlan returned): " <> stat_str(r.timing_us.plan_built)
      )

      IO.puts(
        "provider prepare_request (callback call -> return): " <>
          stat_str(r.timing_us.provider_prepare)
      )

      IO.puts(
        "stream start (start_planned_stream call -> attach_stream call): " <>
          stat_str(r.timing_us.stream_start)
      )

      IO.puts(
        "provider attach_stream (callback call -> return): " <>
          stat_str(r.timing_us.provider_attach)
      )

      IO.puts("core (pre-transport minus the three spans above): " <> stat_str(r.timing_us.core))

      IO.puts(
        "pre-transport (entry -> request prepared): " <> stat_str(r.timing_us.pre_transport)
      )

      IO.puts("end-to-end untraced (incl. replay/decode): " <> stat_str(r.timing_us.end_to_end))
      IO.puts("ReqLLM.plan/3 untraced: " <> stat_str(r.timing_us.diagnostic_plan))

      IO.puts(
        "named counts stable (two identical consecutive passes): #{r.deterministic}; passes needed: whole request #{r.attempts.whole}, pre-transport #{r.attempts.pre_transport}"
      )

      p = r.production_calls

      IO.puts(
        "name-agnostic production calls: pre-transport #{p.pre_transport_min}..#{p.pre_transport_max}, whole request #{p.whole_request} (#{p.whole_request_min}..#{p.whole_request_max} over #{p.whole_request_passes} passes; stream delivery #{p.stream_delivery_min}..#{p.stream_delivery_max}, other #{p.excluding_stream_delivery_min}..#{p.excluding_stream_delivery_max})"
      )

      IO.puts(capture_line(r.whole_request_capture))
      IO.puts(drain_line(r.drain))
      IO.puts(agreement_line(r.named_count_agreement))
      IO.puts(other_agreement_line(r.other_count_agreement))
      IO.puts("counter groups (pre-transport / whole request; frozen + successors):")

      for g <- r.groups do
        detail =
          g.members |> Enum.sort() |> Enum.map_join(", ", fn {name, n} -> "#{name}=#{n}" end)

        IO.puts(
          "  #{g.group}: #{g.pre_transport} / #{g.whole}  (frozen #{g.frozen} + successors #{g.successors})  [#{detail}]"
        )
      end

      print_lifecycle(r.lifecycle)
      IO.puts("")
    end
  end

  defp capture_line(%{complete: true} = c),
    do:
      "whole-request capture: complete in #{c.passes}/#{c.passes} passes (waited up to #{c.wait_us_max} us for up to #{c.processes_awaited_max} processes)"

  defp capture_line(c),
    do:
      "whole-request capture: INCOMPLETE in #{c.incomplete_passes}/#{c.passes} passes (#{Enum.join(c.reasons, ", ")}; still running: #{Enum.join(c.unfinished, "; ")})"

  defp drain_line(%{complete: true} = d),
    do:
      "earlier work drained before all #{d.passes} counted passes (waited up to #{d.wait_us_max} us for up to #{d.processes_awaited_max} processes)"

  defp drain_line(d),
    do:
      "earlier work NOT drained before #{d.failed_passes}/#{d.passes} counted passes (#{Enum.join(d.reasons, ", ")}; still running: #{Enum.join(d.unfinished, "; ")})"

  defp agreement_line(a) do
    parts =
      for {window, w} <- [whole_request: a.whole_request, pre_transport: a.pre_transport] do
        if w.distinct == 1,
          do: "#{window} agreed in #{w.passes}/#{w.passes} passes",
          else:
            "#{window} DISAGREED: #{w.distinct} distinct results over #{w.passes} passes (#{Enum.join(w.groups_differing, ", ")})"
      end

    "named counts: " <> Enum.join(parts, "; ")
  end

  defp other_agreement_line(%{distinct: distinct} = o) when distinct <= 1,
    do: "other (non-delivery) counts: agreed in #{o.passes} complete, drained passes"

  defp other_agreement_line(o) do
    named =
      if o.named_counts_agreed, do: "named counts agreed", else: "named counts also differed"

    "other (non-delivery) counts DISAGREED: #{Enum.join(o.values, ", ")} over #{o.passes} complete, drained passes; #{named}"
  end

  defp print_lifecycle(nil), do: :ok

  defp print_lifecycle(lifecycle) do
    IO.puts("stream lifecycle (trigger -> released; calls from open to release):")

    for variant <- @lifecycle_variants do
      l = Map.fetch!(lifecycle, variant)
      p = l.production_calls

      held =
        if variant == :owner_return,
          do: ", handle held until close #{l.handle_held_until_close}/#{l.runs + l.count_passes}",
          else: ""

      IO.puts(
        "  #{variant}: transport #{stat_str(l.timing_us.transport_release)}; handle #{stat_str(l.timing_us.handle_release)}; " <>
          "calls #{p.total_min}..#{p.total_max} (stream delivery #{p.stream_delivery_min}..#{p.stream_delivery_max}, other #{p.excluding_stream_delivery_min}..#{p.excluding_stream_delivery_max}); " <>
          "unreleased transport #{l.transport_unreleased}, handle #{l.handle_unreleased}#{held}"
      )
    end
  end

  defp write_json(meta, reports) do
    if @json_path do
      File.mkdir_p!(Path.dirname(@json_path))

      File.write!(
        @json_path,
        Jason.encode_to_iodata!(%{meta: meta, cases: reports}, pretty: true)
      )
    end
  end

  defp finish(reports) do
    missing =
      for r <- reports,
          r.boundary_missing != [],
          do: "#{r.label} (#{Enum.join(r.boundary_missing, ", ")})"

    unstable = for r <- reports, not r.deterministic, do: r.label
    incomplete = for r <- reports, not r.whole_request_capture.complete, do: r.label
    undrained = for r <- reports, not r.drain.complete, do: r.label

    unreleased =
      for r <- reports,
          r.lifecycle,
          {variant, l} <- r.lifecycle,
          l.transport_unreleased > 0 or l.handle_unreleased > 0 or
            l.processes.servers != [1] or l.processes.producers != [1] or
            l.processes.handles != [1],
          do: "#{r.label} #{variant}"

    if missing != [] do
      IO.puts(:stderr, "boundary events not reached for: #{Enum.join(missing, ", ")}")
    end

    if unstable != [] do
      IO.puts(:stderr, "counts not deterministic for: #{Enum.join(unstable, ", ")}")
    end

    if unreleased != [] do
      IO.puts(
        :stderr,
        "stream lifecycle not released or not observed for: #{Enum.join(unreleased, ", ")}"
      )
    end

    if incomplete != [] do
      IO.puts(:stderr, "whole-request capture incomplete for: #{Enum.join(incomplete, ", ")}")
    end

    if undrained != [] do
      IO.puts(
        :stderr,
        "earlier work not drained before a counted pass for: #{Enum.join(undrained, ", ")}"
      )
    end

    if missing != [] or unstable != [] or incomplete != [] or undrained != [] or unreleased != [],
      do: System.halt(3)
  end
end

ReqLLM.Bench.PlanningBaseline.main()

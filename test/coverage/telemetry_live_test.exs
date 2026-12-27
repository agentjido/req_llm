defmodule ReqLLM.Coverage.TelemetryLiveTest do
  use ExUnit.Case, async: false

  alias ReqLLM.ProviderTest.Comprehensive
  alias ReqLLM.Test.{Env, ModelMatrix}

  @events [
    [:req_llm, :request, :start],
    [:req_llm, :request, :stop],
    [:req_llm, :request, :exception],
    [:req_llm, :reasoning, :start],
    [:req_llm, :reasoning, :update],
    [:req_llm, :reasoning, :stop],
    [:req_llm, :token_usage]
  ]

  @moduletag :coverage
  if Env.fixtures_mode() == :record, do: @moduletag(:integration)
  @moduletag :fixture_reuse
  @moduletag timeout: 300_000

  setup do
    test_pid = self()
    suffix = System.unique_integer([:positive])

    :telemetry.attach_many(
      "req-llm-live-telemetry-#{suffix}",
      @events,
      fn name, measurements, metadata, _ ->
        send(test_pid, {:telemetry_event, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach("req-llm-live-telemetry-#{suffix}")
    end)

    :ok
  end

  for provider <- [:openai, :anthropic, :google] do
    @provider provider
    @tag provider: @provider
    test "#{@provider} emits correlated sync and streaming telemetry for reasoning requests" do
      model_spec = reasoning_model_spec!(@provider)
      Comprehensive.reasoning(@provider, model_spec)

      assert [sync_events, stream_events] =
               Enum.chunk_by(collect_events(), & &1.metadata.request_id)

      sync = assert_reasoning_lifecycle(sync_events, :sync, @provider)
      stream = assert_reasoning_lifecycle(stream_events, :stream, @provider)
      refute sync.request_id == stream.request_id
    end
  end

  defp reasoning_model_spec!(provider) do
    models =
      case Env.fixtures_mode() do
        :record ->
          ModelMatrix.models_for_provider(provider, operation: :text)

        :replay ->
          :req_llm
          |> Application.fetch_env!(:sample_text_models)
          |> Enum.filter(fn spec ->
            String.starts_with?(spec, "#{provider}:") and Comprehensive.sample?(spec, :reasoning)
          end)
      end

    models
    |> Enum.find(&Comprehensive.supports_reasoning?/1)
    |> case do
      nil -> raise "No reasoning-capable model available for #{provider}"
      model_spec -> model_spec
    end
  end

  defp collect_events(acc \\ []) do
    receive do
      {:telemetry_event, name, measurements, metadata} ->
        collect_events([%{name: name, measurements: measurements, metadata: metadata} | acc])
    after
      25 -> Enum.reverse(acc)
    end
  end

  defp assert_reasoning_lifecycle(events, mode, provider) do
    request_start = single_event(events, [:req_llm, :request, :start])
    request_stop = single_event(events, [:req_llm, :request, :stop])
    reasoning_start = single_event(events, [:req_llm, :reasoning, :start])
    reasoning_stop = single_event(events, [:req_llm, :reasoning, :stop])
    token_usage = single_event(events, [:req_llm, :token_usage])
    updates = Enum.filter(events, &(&1.name == [:req_llm, :reasoning, :update]))
    request_id = request_start.metadata.request_id

    refute Enum.any?(events, &(&1.name == [:req_llm, :request, :exception]))

    assert request_start.metadata.mode == mode
    assert request_stop.metadata.mode == mode
    refute is_nil(request_id)
    assert request_stop.metadata.request_id == request_id
    assert reasoning_start.metadata.request_id == request_id
    assert reasoning_stop.metadata.request_id == request_id
    assert token_usage.metadata.request_id == request_id
    assert Enum.all?(updates, &(&1.metadata.request_id == request_id))

    assert request_stop.metadata.reasoning[:supported?]
    assert request_stop.metadata.reasoning[:requested?]
    assert request_stop.metadata.reasoning[:effective?]
    assert is_map(request_stop.metadata.usage)
    assert request_stop.metadata.finish_reason != nil

    case provider do
      :openai ->
        assert request_stop.metadata.reasoning.effective_effort in [
                 :minimal,
                 :low,
                 :medium,
                 :high,
                 :xhigh,
                 :default
               ]

      :anthropic ->
        assert is_integer(request_stop.metadata.reasoning.effective_budget_tokens)
        assert request_stop.metadata.reasoning.effective_budget_tokens > 0

      :google ->
        case request_stop.metadata.reasoning do
          %{effective_budget_tokens: nil, effective_effort: effort} ->
            assert effort == :low

          %{effective_budget_tokens: budget} ->
            assert is_integer(budget) and budget > 0
        end
    end

    %{request_id: request_id, request_stop: request_stop.metadata}
  end

  defp single_event(events, name) do
    events
    |> Enum.filter(&(&1.name == name))
    |> case do
      [event] -> event
      other -> flunk("Expected one #{inspect(name)} event, got #{inspect(other)}")
    end
  end
end

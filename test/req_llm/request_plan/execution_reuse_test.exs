defmodule ReqLLM.RequestPlan.ExecutionReuseTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter
  alias ReqLLM.Providers
  alias ReqLLM.ProviderTest.Comprehensive
  alias ReqLLM.RequestPlan
  alias ReqLLM.Test.CallTrace

  test "confirms a stable explicit route without a second surface selection" do
    model =
      ReqLLM.model!(%{provider: :openai, id: "route", extra: %{wire: %{protocol: "openai_chat"}}})

    {:ok, plan} = RequestPlan.from_resolved(model, :chat, Providers.OpenAI, [], :req)
    assert plan.surface == :openai_chat_completions

    {result, calls} =
      CallTrace.calls(
        [{RequestPlan, :openai_surface, 1}],
        fn -> RequestPlan.build_resolved(plan, model, []) end
      )

    assert result == {:ok, plan}
    assert calls == []

    changed = %{model | extra: %{wire: %{protocol: "openai_responses"}}}
    assert {:ok, %{surface: :openai_responses}} = RequestPlan.build_resolved(plan, changed, [])
  end

  test "preserves an inferred route warning without inferring the same surface twice" do
    for id <- ["gpt-5", "custom-chat"] do
      model = %LLMDB.Model{provider: :openai, id: id}
      {:ok, plan} = RequestPlan.from_resolved(model, :chat, Providers.OpenAI, [], :req)
      assert [_] = plan.warnings

      {result, calls} =
        CallTrace.calls(
          [{RequestPlan, :openai_surface, 1}],
          fn -> RequestPlan.build_resolved(plan, model, []) end
        )

      assert result == {:ok, plan}
      assert calls == []
      changed = %{model | provider_model_id: "gpt-5"}
      assert {:ok, %{surface: :openai_responses}} = RequestPlan.build_resolved(plan, changed, [])
    end
  end

  test "checks adaptive thinking once per Anthropic translation" do
    for id <- ["claude-haiku-4-5-20251001", "claude-opus-4-8"],
        effort <- [nil, :low, :default, :none] do
      model = ReqLLM.model!("anthropic:" <> id)
      opts = [reasoning_effort: effort, temperature: 0.2, top_p: 0.8]

      {result, calls} =
        CallTrace.calls(
          [{ReqLLM.ModelHelpers, :adaptive_thinking_required?, 1}],
          fn -> Providers.Anthropic.translate_options(:chat, model, opts) end
        )

      assert {translated, warnings} = result
      refute Keyword.has_key?(translated, :reasoning_effort)
      assert Enum.any?(warnings, &String.contains?(&1, ":top_p"))

      assert [[^model]] =
               CallTrace.calls_to(calls, ReqLLM.ModelHelpers, :adaptive_thinking_required?)
    end
  end

  test "checks a shared Responses requirement once and keeps the first validation error" do
    model = ReqLLM.model!("openai:gpt-6.3-astra")
    opts = [provider_options: [access_programs: %{cyber: "standard"}, persistent_reasoning: true]]

    {result, calls} =
      CallTrace.calls(
        [{RequestPlan, :openai_surface, 1}],
        fn -> Providers.OpenAI.pre_validate_options(:chat, model, opts) end
      )

    assert result == opts
    assert [[^model]] = CallTrace.calls_to(calls, RequestPlan, :openai_surface)

    error =
      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        Providers.OpenAI.pre_validate_options(:embedding, model, opts)
      end

    assert error.parameter ==
             "access_programs requires an OpenAI Responses API generation request"
  end

  for {provider, spec, operation, scenario} <- [
        {:openai, "openai:gpt-6-luna", :object, :object_streaming},
        {:anthropic, "anthropic:claude-haiku-4-5-20251001", :object, :object_streaming},
        {:anthropic, "anthropic:claude-haiku-4-5-20251001", :chat, :streaming}
      ] do
    @provider provider
    @spec_id spec
    @operation operation
    @scenario_id scenario

    test "#{provider} #{operation} streams reuse the selected plan and start one deadline" do
      {_result, calls} =
        CallTrace.calls(
          [
            {RequestPlan, :build, 3},
            {RequestPlan, :from_resolved_stream, 5},
            {Adapter, :stream_transport, 3},
            {Adapter, :attach_planned_stream, 4},
            {ReqLLM.TimeoutBudget, :total_timeout, 1}
          ],
          fn -> apply(Comprehensive, @scenario_id, [@provider, @spec_id]) end,
          spawned: true
        )

      assert [[_, @operation, _, _, :finch]] =
               CallTrace.calls_to(calls, RequestPlan, :from_resolved_stream)

      assert [[_, _, _]] = CallTrace.calls_to(calls, Adapter, :stream_transport)

      assert [[plan, _context, opts, _finch]] =
               CallTrace.calls_to(calls, Adapter, :attach_planned_stream)

      assert plan.operation == @operation
      assert plan.transport == :finch
      if @operation == :object, do: assert(opts[:compiled_schema])
      assert CallTrace.calls_to(calls, RequestPlan, :build) == []
      assert [[_]] = CallTrace.calls_to(calls, ReqLLM.TimeoutBudget, :total_timeout)
    end
  end
end

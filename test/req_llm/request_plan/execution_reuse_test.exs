defmodule ReqLLM.RequestPlan.ExecutionReuseTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Providers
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
end
